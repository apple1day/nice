//go:build !linux && !darwin

package main

import (
	"errors"
	"io/fs"
)

func videoFileIdentity(info fs.FileInfo) (string, error) {
	return "", errors.New("safe video generations require Linux or macOS filesystem metadata")
}

func videoFileObjectID(info fs.FileInfo) (string, error) {
	return "", errors.New("safe video identities require Linux or macOS filesystem metadata")
}
