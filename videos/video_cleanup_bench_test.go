package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"io/fs"
	"math/rand"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
)

// These benchmarks write and sync real, non-sparse bytes before timing. They
// deliberately do not evict the host's page cache: results describe this host
// and its cached filesystem, not cold-disk or phone performance. Change the
// working set with NICE_VIDEO_BENCH_MIB=64,256,1024. The delete benchmark needs
// approximately three times the selected file size in temporary disk space.
// testing.TempDir uses TMPDIR: point it at the intended disk explicitly rather
// than assuming the host's /tmp is disk-backed (it may be tmpfs).
func videoBenchmarkSizes(b *testing.B) []int64 {
	b.Helper()
	value := os.Getenv("NICE_VIDEO_BENCH_MIB")
	if value == "" {
		value = "64,256"
	}
	var sizes []int64
	for _, part := range strings.Split(value, ",") {
		mib, err := strconv.ParseInt(strings.TrimSpace(part), 10, 64)
		if err != nil || mib < 1 || mib > 16384 {
			b.Fatalf("NICE_VIDEO_BENCH_MIB must contain comma-separated sizes from 1 to 16384 MiB: %q", value)
		}
		sizes = append(sizes, mib<<20)
	}
	return sizes
}

func writeVideoBenchmarkFixture(b *testing.B, path string, size int64) string {
	b.Helper()
	file, err := os.Create(path)
	if err != nil {
		b.Fatal(err)
	}
	defer file.Close()
	hash := sha256.New()
	buffer := make([]byte, 1<<20)
	random := rand.New(rand.NewSource(1))
	for remaining := size; remaining > 0; {
		block := buffer[:min(int64(len(buffer)), remaining)]
		if _, err := random.Read(block); err != nil {
			b.Fatal(err)
		}
		if _, err := file.Write(block); err != nil {
			b.Fatal(err)
		}
		_, _ = hash.Write(block)
		remaining -= int64(len(block))
	}
	if err := file.Sync(); err != nil {
		b.Fatal(err)
	}
	return hex.EncodeToString(hash.Sum(nil))
}

// Keep the pre-optimization implementation here so the two readers can be
// compared against identical bytes, Go versions and CPU/cache conditions.
func legacyVideoBenchmarkDigest(ctx context.Context, file *os.File, before fs.FileInfo) (string, error) {
	if _, err := file.Seek(0, io.SeekStart); err != nil {
		return "", err
	}
	hash := sha256.New()
	count, err := io.CopyBuffer(hash, legacyVideoBenchmarkReader{ctx, file}, make([]byte, 256*1024))
	if err != nil {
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

type legacyVideoBenchmarkReader struct {
	ctx  context.Context
	file *os.File
}

func (r legacyVideoBenchmarkReader) Read(bytes []byte) (int, error) {
	if err := r.ctx.Err(); err != nil {
		return 0, err
	}
	return r.file.Read(bytes)
}

func BenchmarkVideoCleanupDigest(b *testing.B) {
	for _, size := range videoBenchmarkSizes(b) {
		b.Run(fmt.Sprintf("MiB%d", size>>20), func(b *testing.B) {
			path := filepath.Join(b.TempDir(), "fixture.mp4")
			expected := writeVideoBenchmarkFixture(b, path, size)
			for _, implementation := range []struct {
				name string
				read func(context.Context, *os.File, fs.FileInfo) (string, error)
			}{
				{"Legacy256KiB", legacyVideoBenchmarkDigest},
				{"Current", videoContentDigest},
			} {
				b.Run(implementation.name, func(b *testing.B) {
					file, err := os.Open(path)
					if err != nil {
						b.Fatal(err)
					}
					defer file.Close()
					info, err := file.Stat()
					if err != nil {
						b.Fatal(err)
					}
					b.ReportAllocs()
					b.SetBytes(2 * size) // Two complete reads per video, not one.
					b.ResetTimer()
					for i := 0; i < b.N; i++ {
						for pass := 0; pass < 2; pass++ {
							digest, err := implementation.read(context.Background(), file, info)
							if err != nil || digest != expected {
								b.Fatalf("pass %d: digest=%q, error=%v", pass+1, digest, err)
							}
						}
					}
					b.StopTimer()
					b.ReportMetric(float64(size)*float64(b.N)/(1<<20)/b.Elapsed().Seconds(), "video-MiB/s")
				})
			}
		})
	}
}

func cloneVideoBenchmarkFixture(b *testing.B, source, target string) string {
	b.Helper()
	src, err := os.Open(source)
	if err != nil {
		b.Fatal(err)
	}
	defer src.Close()
	dst, err := os.Create(target)
	if err != nil {
		b.Fatal(err)
	}
	if _, err := io.Copy(dst, src); err != nil {
		dst.Close()
		b.Fatal(err)
	}
	if err := dst.Sync(); err != nil {
		dst.Close()
		b.Fatal(err)
	}
	if err := dst.Close(); err != nil {
		b.Fatal(err)
	}
	info, err := os.Lstat(target)
	if err != nil {
		b.Fatal(err)
	}
	version, err := videoVersion(filepath.Dir(target), filepath.Base(target), info)
	if err != nil {
		b.Fatal(err)
	}
	return version
}

func BenchmarkVideoCleanupDelete(b *testing.B) {
	const batchSize = 2
	for _, size := range videoBenchmarkSizes(b) {
		b.Run(fmt.Sprintf("MiB%d", size>>20), func(b *testing.B) {
			seed := filepath.Join(b.TempDir(), "seed.mp4")
			writeVideoBenchmarkFixture(b, seed, size)
			// Clients controls independent HTTP callers; the production scheduler
			// still applies its own configured limit. The original main branch
			// serializes both callers through its global videoDeleteMu.
			for _, clients := range []int{1, 2} {
				b.Run(fmt.Sprintf("Clients%d", clients), func(b *testing.B) {
					b.StopTimer()
					root := b.TempDir()
					b.ReportAllocs()
					b.SetBytes(2 * batchSize * size)
					for i := 0; i < b.N; i++ {
						versions := make([]string, batchSize)
						for j := range versions {
							versions[j] = cloneVideoBenchmarkFixture(b, seed, filepath.Join(root, fmt.Sprintf("movie-%d.mp4", j)))
						}
						b.StartTimer()
						jobs := make(chan int, batchSize)
						failures := make(chan error, batchSize)
						for j := range versions {
							jobs <- j
						}
						close(jobs)
						var workers sync.WaitGroup
						for worker := 0; worker < clients; worker++ {
							workers.Add(1)
							go func() {
								defer workers.Done()
								for j := range jobs {
									request := httptest.NewRequest(http.MethodDelete, fmt.Sprintf("/api/videos/movie-%d.mp4", j), nil)
									request.Header.Set("If-Match", `"`+versions[j]+`"`)
									response := httptest.NewRecorder()
									serveVersionedVideoDelete(response, request, root)
									if response.Code != http.StatusOK {
										failures <- fmt.Errorf("delete %d: HTTP %d %s", j, response.Code, response.Body)
									}
								}
							}()
						}
						workers.Wait()
						close(failures)
						b.StopTimer()
						for err := range failures {
							b.Fatal(err)
						}
						for j := range versions {
							if _, err := os.Lstat(filepath.Join(root, fmt.Sprintf("movie-%d.mp4", j))); !os.IsNotExist(err) {
								b.Fatalf("deleted file %d still exists: %v", j, err)
							}
						}
					}
					b.ReportMetric(batchSize, "videos/op")
					b.ReportMetric(float64(batchSize*size)*float64(b.N)/(1<<20)/b.Elapsed().Seconds(), "video-MiB/s")
				})
			}
		})
	}
}
