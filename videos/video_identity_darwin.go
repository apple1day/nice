package main

import (
	"errors"
	"fmt"
	"io/fs"
	"syscall"
)

func videoFileIdentity(info fs.FileInfo) (string, error) {
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok || !info.Mode().IsRegular() {
		return "", errors.New("filesystem does not expose a safe video generation")
	}
	return fmt.Sprintf("%d:%d:%d:%d", stat.Dev, stat.Ino, stat.Ctimespec.Sec, stat.Ctimespec.Nsec), nil
}

// Unlike a generation, this identity survives our own rename/link operations.
// It is only sufficient for recovery when accompanied by a complete digest.
func videoFileObjectID(info fs.FileInfo) (string, error) {
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok || !info.Mode().IsRegular() {
		return "", errors.New("filesystem does not expose a safe video identity")
	}
	return fmt.Sprintf("%d:%d", stat.Dev, stat.Ino), nil
}
