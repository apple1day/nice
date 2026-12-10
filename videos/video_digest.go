package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"io"
	"io/fs"
	"os"
	"sync"
)

const videoDigestBufferSize = 256 * 1024

// Exactly two reusable buffers overlap the next disk read with hashing the
// preceding block. Memory does not grow with the video size or read-ahead.
var videoDigestBuffers = sync.Pool{New: func() any {
	return new([2 * videoDigestBufferSize]byte)
}}

// Full content hashes are restricted to explicit cleanup verification. Exact
// generation checks still bracket every complete pass; no digest is cached or
// shared between the pre-stage and post-stage verification.
func videoContentDigest(ctx context.Context, file *os.File, before fs.FileInfo) (string, error) {
	if err := ctx.Err(); err != nil {
		return "", err
	}
	current, err := file.Stat()
	if err != nil {
		return "", err
	}
	if !sameVideoSnapshot(before, current) {
		return "", errVideoChanged
	}
	if _, err := file.Seek(0, io.SeekStart); err != nil {
		return "", err
	}
	hash := sha256.New()
	var count int64
	if before.Size() <= videoDigestBufferSize {
		// Avoid starting a producer for files that fit in one block.
		buffers := videoDigestBuffers.Get().(*[2 * videoDigestBufferSize]byte)
		count, err = io.CopyBuffer(hash, videoDigestReader{ctx, file}, buffers[:videoDigestBufferSize])
		videoDigestBuffers.Put(buffers)
	} else {
		count, err = copyVideoDigest(ctx, hash, file)
	}
	if err != nil {
		return "", err
	}
	if err := ctx.Err(); err != nil {
		return "", err
	}
	after, err := file.Stat()
	if err != nil {
		return "", err
	}
	if count != before.Size() || !sameVideoSnapshot(before, after) {
		return "", errVideoChanged
	}
	return hex.EncodeToString(hash.Sum(nil)), nil
}

type videoDigestReader struct {
	ctx  context.Context
	file *os.File
}

func (r videoDigestReader) Read(bytes []byte) (int, error) {
	if err := r.ctx.Err(); err != nil {
		return 0, err
	}
	return r.file.Read(bytes)
}

type videoDigestBlock struct {
	bytes []byte
	err   error
}

// copyVideoDigest hashes blocks in file order while at most one following read
// runs ahead. The producer owns a buffer until it hands it to the consumer; the
// consumer returns it only after Write finishes. On cancellation or any error,
// wait for the producer before returning: the caller may immediately Stat, Seek
// for the second full pass, or Close the same file descriptor.
func copyVideoDigest(ctx context.Context, dst io.Writer, src io.Reader) (int64, error) {
	if err := ctx.Err(); err != nil {
		return 0, err
	}
	storage := videoDigestBuffers.Get().(*[2 * videoDigestBufferSize]byte)
	available := make(chan []byte, 2)
	available <- storage[:videoDigestBufferSize:videoDigestBufferSize]
	available <- storage[videoDigestBufferSize:]
	blocks := make(chan videoDigestBlock, 1)
	stop := make(chan struct{})
	finished := make(chan struct{})
	go func() {
		defer close(finished)
		emptyReads := 0
		for {
			var buffer []byte
			select {
			case <-stop:
				return
			case <-ctx.Done():
				return
			case buffer = <-available:
			}
			select {
			case <-stop:
				return
			default:
			}
			// A ready buffer can win the select even after cancellation.
			if ctx.Err() != nil {
				return
			}
			n, err := src.Read(buffer)
			if n == 0 && err == nil {
				emptyReads++
				if emptyReads >= 100 {
					err = io.ErrNoProgress
				}
			} else {
				emptyReads = 0
			}
			select {
			case <-stop:
				return
			case <-ctx.Done():
				return
			case blocks <- videoDigestBlock{buffer[:n], err}:
			}
			if err != nil {
				return
			}
		}
	}()
	defer func() {
		close(stop)
		<-finished
		videoDigestBuffers.Put(storage)
	}()
	var count int64
	for {
		var block videoDigestBlock
		select {
		case <-ctx.Done():
			return count, ctx.Err()
		case block = <-blocks:
		}
		if err := ctx.Err(); err != nil {
			return count, err
		}
		if len(block.bytes) != 0 {
			n, err := dst.Write(block.bytes)
			count += int64(n)
			if err != nil {
				return count, err
			}
			if n != len(block.bytes) {
				return count, io.ErrShortWrite
			}
		}
		if block.err != nil {
			if err := ctx.Err(); err != nil {
				return count, err
			}
			if block.err == io.EOF {
				return count, nil
			}
			return count, block.err
		}
		available <- block.bytes[:cap(block.bytes)]
	}
}
