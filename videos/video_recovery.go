package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"sync"
)

const (
	videoRecoveryFile     = ".recovery.json"
	videoVersionDirectory = ".nice-video-versions"
	videoStateTempPrefix  = ".nice-video-state-"
)

// A completed recovery aliases only one exact physical generation. Any later
// ctime/inode/size/mtime change automatically stops matching this record.
type videoVersionAlias struct {
	Format     int    `json:"format"`
	Root       string `json:"root"`
	Name       string `json:"name"`
	Version    string `json:"version"`
	Generation string `json:"generation"`
}

// The intent is durable before staging. "published" must be durable before
// removing the staged hard link; "verified" binds the final physical generation
// before the alias is published. This also covers a crash with only the journal
// left. A completed journal may never rebind a subsequently modified file.
type videoDeleteRecovery struct {
	Format     int    `json:"format"`
	Root       string `json:"root"`
	Name       string `json:"name"`
	Version    string `json:"version"`
	ObjectID   string `json:"objectID"`
	Size       int64  `json:"size"`
	Modified   int64  `json:"modified"`
	Digest     string `json:"digest"`
	Phase      string `json:"phase"`
	Generation string `json:"generation,omitempty"`
}

// Fixed shards keep the lock table bounded. A restored pathname must not expose
// its temporary ctime generation between publication and durable aliasing.
var videoVersionLocks [64]sync.RWMutex

func videoVersionLock(root, name string) *sync.RWMutex {
	absolute, _ := filepath.Abs(root)
	key := sha256.Sum256([]byte(absolute + "\x00" + name))
	return &videoVersionLocks[int(key[0])%len(videoVersionLocks)]
}

func validVideoVersion(version string) bool {
	_, valid := exactImageVersion(`"` + version + `"`)
	return valid
}

func videoAliasPath(root, name string) string {
	key := sha256.Sum256([]byte(name))
	return filepath.Join(root, videoVersionDirectory, hex.EncodeToString(key[:])+".json")
}

// State files are tiny, regular files in private directories, published with
// atomic rename. Malformed/missing aliases only lose the optimization; they
// never supply evidence for an old version.
func readVideoState(path string, result any) error {
	before, err := os.Lstat(path)
	if err != nil {
		return err
	}
	if !before.Mode().IsRegular() || before.Size() > 16*1024 {
		return errors.New("invalid video recovery state file")
	}
	file, err := os.Open(path)
	if err != nil {
		return err
	}
	defer file.Close()
	after, err := file.Stat()
	if err != nil || !sameVideoSnapshot(before, after) {
		return errors.New("video recovery state changed while opening")
	}
	data, err := io.ReadAll(io.LimitReader(file, 16*1024+1))
	if err != nil {
		return err
	}
	if len(data) > 16*1024 {
		return errors.New("oversized video recovery state")
	}
	after, err = file.Stat()
	if err != nil || !sameVideoSnapshot(before, after) {
		return errors.New("video recovery state changed while reading")
	}
	return json.Unmarshal(data, result)
}

func syncVideoDirectory(path string) error {
	directory, err := os.Open(path)
	if err != nil {
		return err
	}
	defer directory.Close()
	return directory.Sync()
}

func writeVideoState(path string, value any) error {
	data, err := json.Marshal(value)
	if err != nil {
		return err
	}
	directory := filepath.Dir(path)
	file, err := os.CreateTemp(directory, videoStateTempPrefix)
	if err != nil {
		return err
	}
	temporary := file.Name()
	defer os.Remove(temporary)
	if _, err = file.Write(data); err == nil {
		err = file.Sync()
	}
	closeErr := file.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	if err := os.Rename(temporary, path); err != nil {
		return err
	}
	return syncVideoDirectory(directory)
}

func videoRecoveryAlias(root, name, generation string) string {
	directory, err := os.Lstat(filepath.Join(root, videoVersionDirectory))
	if err != nil || !directory.IsDir() {
		return ""
	}
	var alias videoVersionAlias
	absolute, err := filepath.Abs(root)
	if err != nil || readVideoState(videoAliasPath(root, name), &alias) != nil ||
		alias.Format != 1 || alias.Root != absolute || alias.Name != name ||
		alias.Generation != generation || !validVideoVersion(alias.Version) {
		return ""
	}
	return alias.Version
}

func saveVideoRecoveryAlias(root string, recovery videoDeleteRecovery) error {
	directory := filepath.Join(root, videoVersionDirectory)
	if err := os.Mkdir(directory, 0700); err != nil && !errors.Is(err, fs.ErrExist) {
		return err
	}
	info, err := os.Lstat(directory)
	if err != nil {
		return err
	}
	if !info.IsDir() {
		return errors.New("invalid video version directory")
	}
	if err := syncVideoDirectory(root); err != nil {
		return err
	}
	return writeVideoState(videoAliasPath(root, recovery.Name), videoVersionAlias{
		Format: 1, Root: recovery.Root, Name: recovery.Name,
		Version: recovery.Version, Generation: recovery.Generation,
	})
}

func newVideoDeleteRecovery(root, name, version, digest string, info fs.FileInfo) (videoDeleteRecovery, error) {
	absolute, err := filepath.Abs(root)
	if err != nil {
		return videoDeleteRecovery{}, err
	}
	objectID, err := videoFileObjectID(info)
	if err != nil {
		return videoDeleteRecovery{}, err
	}
	return videoDeleteRecovery{Format: 1, Root: absolute, Name: name, Version: version,
		ObjectID: objectID, Size: info.Size(), Modified: info.ModTime().UnixNano(),
		Digest: digest, Phase: "prepared"}, nil
}

func loadVideoDeleteRecovery(root, directory, name string) *videoDeleteRecovery {
	var recovery videoDeleteRecovery
	absolute, err := filepath.Abs(root)
	if err != nil || readVideoState(filepath.Join(directory, videoRecoveryFile), &recovery) != nil ||
		recovery.Format != 1 || recovery.Root != absolute || recovery.Name != name ||
		!validVideoName(name) || !validVideoVersion(recovery.Version) || !validVideoVersion(recovery.Digest) ||
		recovery.ObjectID == "" || recovery.Size < 0 {
		return nil
	}
	switch recovery.Phase {
	case "prepared", "published":
		if recovery.Generation != "" {
			return nil
		}
	case "verified":
		if !validVideoVersion(recovery.Generation) {
			return nil
		}
	default:
		return nil
	}
	return &recovery
}

func (recovery videoDeleteRecovery) matches(info fs.FileInfo) bool {
	objectID, err := videoFileObjectID(info)
	return err == nil && objectID == recovery.ObjectID && info.Size() == recovery.Size &&
		info.ModTime().UnixNano() == recovery.Modified
}

// Remove only our known metadata, never payloads or unexpected directory entries.
func removeVideoDeleteJournal(directory string) error {
	entries, err := os.ReadDir(directory)
	if err != nil {
		return err
	}
	for _, entry := range entries {
		if !entry.Type().IsRegular() || (entry.Name() != videoRecoveryFile && !strings.HasPrefix(entry.Name(), videoStateTempPrefix)) {
			return errors.New("video recovery directory still contains a payload")
		}
	}
	for _, entry := range entries {
		if err := os.Remove(filepath.Join(directory, entry.Name())); err != nil {
			return err
		}
	}
	if err := os.Remove(directory); err != nil {
		return err
	}
	return syncVideoDirectory(filepath.Dir(directory))
}

type videoRecoveryHooks struct {
	afterLink     func()
	afterUnlink   func()
	afterVerified func()
	afterAlias    func()
}

// A cancelled network request must still finish its local rollback. Recovery
// reads the complete file independently of that cancelled context, bracketed by
// exact generation checks, and never replaces a different file at the old name.
func restoreStagedVideo(root, directory, name string, recovery *videoDeleteRecovery, hooks videoRecoveryHooks) error {
	lock := videoVersionLock(root, name)
	lock.Lock()
	defer lock.Unlock()
	staged := filepath.Join(directory, name)
	path := filepath.Join(root, name)
	stagedInfo, stagedErr := os.Lstat(staged)
	if stagedErr != nil && !errors.Is(stagedErr, fs.ErrNotExist) {
		return stagedErr
	}
	if stagedErr == nil {
		if !stagedInfo.Mode().IsRegular() {
			return errors.New("invalid staged video")
		}
		// A verified journal can only be left after the payload was unlinked.
		if recovery != nil && recovery.Phase == "verified" {
			return errors.New("verified recovery unexpectedly contains a staged video")
		}
		if recovery != nil && !recovery.matches(stagedInfo) {
			recovery = nil
		}
		current, err := os.Lstat(path)
		if errors.Is(err, fs.ErrNotExist) {
			if err := os.Link(staged, path); err != nil {
				return err
			}
		} else if err != nil {
			return err
		} else if !current.Mode().IsRegular() || !os.SameFile(stagedInfo, current) {
			return fs.ErrExist
		}
		if hooks.afterLink != nil {
			hooks.afterLink()
		}
		if err := syncVideoDirectory(root); err != nil {
			return err
		}
		if recovery != nil {
			recovery.Phase = "published"
			if err := writeVideoState(filepath.Join(directory, videoRecoveryFile), recovery); err != nil {
				return err
			}
		} else {
			// An unverified restoration must not leave a usable recovery intent.
			if err := os.Remove(filepath.Join(directory, videoRecoveryFile)); err != nil && !errors.Is(err, fs.ErrNotExist) {
				return err
			}
			if err := syncVideoDirectory(directory); err != nil {
				return err
			}
		}
		// Recheck both names before removing the staged link. A conflicting
		// original name must leave the staged payload available for recovery.
		current, err = os.Lstat(path)
		latest, stageErr := os.Lstat(staged)
		if err != nil || stageErr != nil || !current.Mode().IsRegular() || !latest.Mode().IsRegular() ||
			!os.SameFile(stagedInfo, current) || !os.SameFile(stagedInfo, latest) {
			return errVideoChanged
		}
		if err := os.Remove(staged); err != nil {
			return err
		}
		if hooks.afterUnlink != nil {
			hooks.afterUnlink()
		}
		if err := syncVideoDirectory(directory); err != nil {
			return err
		}
	} else if recovery == nil || recovery.Phase == "prepared" {
		// No payload: staging never happened, or deletion already committed.
		// A mere intent is never evidence for rebinding a visible file.
		return removeVideoDeleteJournal(directory)
	}
	if recovery == nil {
		return removeVideoDeleteJournal(directory)
	}
	file, info, err := openVersionedVideo(root, name)
	if err != nil {
		return err
	}
	defer file.Close()
	if !recovery.matches(info) {
		_ = removeVideoDeleteJournal(directory)
		return errVideoChanged
	}
	generation, err := rawVideoVersion(root, name, info)
	if err != nil {
		return err
	}
	if recovery.Phase == "verified" && recovery.Generation != generation {
		_ = removeVideoDeleteJournal(directory)
		return errVideoChanged
	}
	digest, err := videoContentDigest(context.Background(), file, info)
	if err != nil {
		return err
	}
	if digest != recovery.Digest {
		_ = removeVideoDeleteJournal(directory)
		return errVideoChanged
	}
	// Persist the final inode metadata as well as the directory entries before
	// recording a generation that must remain valid across a machine restart.
	if err := file.Sync(); err != nil {
		return err
	}
	if err := videoStillAtPath(root, name, info); err != nil {
		return err
	}
	recovery.Phase, recovery.Generation = "verified", generation
	if err := writeVideoState(filepath.Join(directory, videoRecoveryFile), recovery); err != nil {
		return err
	}
	if hooks.afterVerified != nil {
		hooks.afterVerified()
	}
	if err := videoStillAtPath(root, name, info); err != nil {
		return err
	}
	if err := saveVideoRecoveryAlias(root, *recovery); err != nil {
		return err
	}
	if hooks.afterAlias != nil {
		hooks.afterAlias()
	}
	if err := videoStillAtPath(root, name, info); err != nil {
		return err
	}
	return removeVideoDeleteJournal(directory)
}

// Discovery accepts old one-file staging directories too. Unknown entries and
// unsafe paths are preserved for manual inspection, never recursively removed.
func recoverVideoDeleteDirectory(root, directory string) error {
	entries, err := os.ReadDir(directory)
	if err != nil {
		return err
	}
	name := ""
	for _, entry := range entries {
		if !entry.Type().IsRegular() {
			return errors.New("unexpected video recovery directory entry")
		}
		if entry.Name() == videoRecoveryFile || strings.HasPrefix(entry.Name(), videoStateTempPrefix) {
			continue
		}
		if !validVideoName(entry.Name()) || name != "" {
			return errors.New("unexpected video recovery payload")
		}
		name = entry.Name()
	}
	if name == "" {
		var recovery videoDeleteRecovery
		if err := readVideoState(filepath.Join(directory, videoRecoveryFile), &recovery); err != nil || !validVideoName(recovery.Name) {
			return removeVideoDeleteJournal(directory)
		}
		name = recovery.Name
	}
	recovery := loadVideoDeleteRecovery(root, directory, name)
	if err := restoreStagedVideo(root, directory, name, recovery, videoRecoveryHooks{}); err != nil {
		return fmt.Errorf("restore %q: %w", name, err)
	}
	return nil
}
