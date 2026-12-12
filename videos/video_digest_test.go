package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func digestFixture(size int) []byte {
	data := make([]byte, size)
	// Every block differs, so reuse or out-of-order hashing cannot pass merely
	// because a large test file consists of repeated identical blocks.
	var value uint32 = 0x93741
	for i := range data {
		value ^= value << 13
		value ^= value >> 17
		value ^= value << 5
		data[i] = byte(value)
	}
	return data
}

func TestVideoContentDigestStreamsCompleteFiles(t *testing.T) {
	for _, size := range []int{0, 1, videoDigestBufferSize - 1, videoDigestBufferSize,
		videoDigestBufferSize + 1, 2*videoDigestBufferSize + 17, 16*videoDigestBufferSize + 31} {
		t.Run(fmt.Sprint(size), func(t *testing.T) {
			body := digestFixture(size)
			path := filepath.Join(t.TempDir(), "movie.mp4")
			if err := os.WriteFile(path, body, 0600); err != nil {
				t.Fatal(err)
			}
			file, err := os.Open(path)
			if err != nil {
				t.Fatal(err)
			}
			defer file.Close()
			before, err := file.Stat()
			if err != nil {
				t.Fatal(err)
			}
			want := sha256.Sum256(body)
			// Reusing the same descriptor exercises the join-before-Seek rule.
			for pass := 0; pass < 2; pass++ {
				got, err := videoContentDigest(context.Background(), file, before)
				if err != nil || got != hex.EncodeToString(want[:]) {
					t.Fatalf("pass %d: digest %s, error %v", pass, got, err)
				}
			}
		})
	}
}

type digestReadFunc func([]byte) (int, error)

func (f digestReadFunc) Read(p []byte) (int, error) { return f(p) }

type digestWriteFunc func([]byte) (int, error)

func (f digestWriteFunc) Write(p []byte) (int, error) { return f(p) }

func TestVideoDigestPipelineHandlesShortReadsAndTerminalData(t *testing.T) {
	readFailure := errors.New("disk read failed")
	for _, terminal := range []error{io.EOF, readFailure} {
		t.Run(terminal.Error(), func(t *testing.T) {
			body := digestFixture(3*videoDigestBufferSize + 39)
			offset := 0
			reader := digestReadFunc(func(p []byte) (int, error) {
				end := min(offset+1027, len(body))
				n := copy(p, body[offset:end])
				offset += n
				if offset == len(body) {
					return n, terminal // Read may return bytes and an error together.
				}
				return n, nil
			})
			var got bytes.Buffer
			count, err := copyVideoDigest(context.Background(), &got, reader)
			wantErr := terminal
			if terminal == io.EOF {
				wantErr = nil
			}
			if !errors.Is(err, wantErr) || count != int64(len(body)) || !bytes.Equal(got.Bytes(), body) {
				t.Fatalf("count %d, error %v, received %d bytes", count, err, got.Len())
			}
		})
	}
}

func TestVideoDigestPipelineRejectsNonProgressAndShortWrites(t *testing.T) {
	count, err := copyVideoDigest(context.Background(), io.Discard,
		digestReadFunc(func([]byte) (int, error) { return 0, nil }))
	if count != 0 || !errors.Is(err, io.ErrNoProgress) {
		t.Fatalf("non-progress reader: count %d, error %v", count, err)
	}
	count, err = copyVideoDigest(context.Background(),
		digestWriteFunc(func(p []byte) (int, error) { return len(p) - 1, nil }),
		bytes.NewReader(digestFixture(3*videoDigestBufferSize)))
	if count != videoDigestBufferSize-1 || !errors.Is(err, io.ErrShortWrite) {
		t.Fatalf("short writer: count %d, error %v", count, err)
	}
}

func awaitDigestSignal(t *testing.T, signal <-chan struct{}) {
	t.Helper()
	select {
	case <-signal:
	case <-time.After(3 * time.Second):
		t.Fatal("digest pipeline did not reach the synchronization point")
	}
}

func TestVideoDigestPipelineWaitsForInFlightReadBeforeReturning(t *testing.T) {
	for _, cancelRequest := range []bool{false, true} {
		t.Run(map[bool]string{false: "writer-error", true: "cancellation"}[cancelRequest], func(t *testing.T) {
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			readStarted := make(chan struct{})
			releaseRead := make(chan struct{})
			var releaseOnce sync.Once
			release := func() { releaseOnce.Do(func() { close(releaseRead) }) }
			defer release()
			var readCalls atomic.Int32
			var readActive atomic.Bool
			reader := digestReadFunc(func(p []byte) (int, error) {
				if readCalls.Add(1) == 1 {
					return copy(p, "first"), nil
				}
				readActive.Store(true)
				close(readStarted)
				<-releaseRead
				readActive.Store(false)
				return copy(p, "last"), io.EOF
			})
			writeFailure := errors.New("hash writer failed")
			writer := digestWriteFunc(func(p []byte) (int, error) {
				<-readStarted
				if cancelRequest {
					cancel()
					return len(p), nil
				}
				return 0, writeFailure
			})
			finished := make(chan error, 1)
			go func() {
				_, err := copyVideoDigest(ctx, writer, reader)
				finished <- err
			}()
			awaitDigestSignal(t, readStarted)
			select {
			case err := <-finished:
				t.Fatalf("returned while a read still owned the buffer and descriptor: %v", err)
			case <-time.After(20 * time.Millisecond):
			}
			release()
			select {
			case err := <-finished:
				want := writeFailure
				if cancelRequest {
					want = context.Canceled
				}
				if !errors.Is(err, want) || readActive.Load() || readCalls.Load() != 2 {
					t.Fatalf("error %v, read active %v, reads %d", err, readActive.Load(), readCalls.Load())
				}
			case <-time.After(3 * time.Second):
				t.Fatal("producer did not exit after the in-flight read completed")
			}
		})
	}
}

func TestVideoDigestPipelineBoundsReadAheadAndCancelsWaitingProducer(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	secondRead := make(chan struct{})
	writeStarted := make(chan struct{})
	releaseWrite := make(chan struct{})
	var releaseOnce sync.Once
	release := func() { releaseOnce.Do(func() { close(releaseWrite) }) }
	defer release()
	var reads atomic.Int32
	reader := digestReadFunc(func(p []byte) (int, error) {
		if reads.Add(1) == 2 {
			close(secondRead)
		}
		return copy(p, "block"), nil
	})
	writer := digestWriteFunc(func(p []byte) (int, error) {
		close(writeStarted)
		<-releaseWrite
		return len(p), nil
	})
	finished := make(chan error, 1)
	go func() {
		_, err := copyVideoDigest(ctx, writer, reader)
		finished <- err
	}()
	awaitDigestSignal(t, writeStarted)
	awaitDigestSignal(t, secondRead)
	if got := reads.Load(); got != 2 {
		t.Fatalf("read-ahead was not bounded to two buffers: %d reads", got)
	}
	cancel()
	release()
	select {
	case err := <-finished:
		if !errors.Is(err, context.Canceled) || reads.Load() != 2 {
			t.Fatalf("error %v, reads %d", err, reads.Load())
		}
	case <-time.After(3 * time.Second):
		t.Fatal("producer leaked while waiting for a free buffer")
	}
}

func TestVideoContentDigestRejectsStaleDescriptorSnapshot(t *testing.T) {
	path := filepath.Join(t.TempDir(), "movie.mp4")
	if err := os.WriteFile(path, digestFixture(2*videoDigestBufferSize), 0600); err != nil {
		t.Fatal(err)
	}
	file, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	before, err := file.Stat()
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Truncate(path, before.Size()-1); err != nil {
		t.Fatal(err)
	}
	got, err := videoContentDigest(context.Background(), file, before)
	if got != "" || !errors.Is(err, errVideoChanged) {
		t.Fatalf("stale snapshot received digest %q, error %v", got, err)
	}
	// Failing the generation check must not consume a large, already stale file.
	if offset, err := file.Seek(0, io.SeekCurrent); err != nil || offset != 0 {
		t.Fatalf("stale file was read: offset %d, error %v", offset, err)
	}
}
