// Package dsym reads the Mach-O debug symbol files (dSYMs) Apple
// toolchains produce, builds a compact symbol index from one, and
// resolves an offset in a binary through that index to the functions,
// files and lines at it, inlined functions included.
//
// It uses only debug/macho and debug/dwarf: no cgo and no external tools.
package dsym

import (
	"bytes"
	"debug/macho"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"
)

// ErrNotMachO is returned for data that is neither a thin nor a universal
// Mach-O file.
var ErrNotMachO = errors.New("dsym: not a Mach-O file")

// Slice is one architecture's part of a Mach-O file: the whole file when
// it is thin, one member when it is universal.
type Slice struct {
	// UUID is the slice's LC_UUID, valid when HasUUID is set.
	UUID    [16]byte
	HasUUID bool
	// Arch names the slice's architecture as Apple tools do, such as
	// arm64 or x86_64.
	Arch string
	// HasDWARF reports whether the slice has a __DWARF,__debug_info
	// section.
	HasDWARF bool
	// Data is the slice's own bytes, a thin Mach-O file.
	Data []byte
}

// loadCmdUUID is LC_UUID.
const loadCmdUUID = 0x1b

// maxSlices caps the members of a universal file. Apple's dSYMs have one
// to three; each member is indexed and stored on its own.
const maxSlices = 8

// Slices splits a thin or universal Mach-O file into its slices. It reads
// each slice's UUID, architecture and whether it has DWARF; it does not
// read the DWARF itself. A universal file with more than maxSlices members,
// or with members that share bytes, is refused.
func Slices(data []byte) (out []Slice, err error) {
	// As in Build, a panic in debug/macho on malformed input becomes an
	// error.
	defer func() {
		if r := recover(); r != nil {
			out, err = nil, fmt.Errorf("%w: malformed: %v", ErrNotMachO, r)
		}
	}()
	fat, err := macho.NewFatFile(bytes.NewReader(data))
	if err == nil {
		defer func() { _ = fat.Close() }()
		if len(fat.Arches) > maxSlices {
			return nil, fmt.Errorf("%w: a universal file of %d members, more than %d", ErrNotMachO, len(fat.Arches), maxSlices)
		}
		out = make([]Slice, 0, len(fat.Arches))
		for i, a := range fat.Arches {
			end := uint64(a.Offset) + uint64(a.Size)
			if end > uint64(len(data)) {
				return nil, fmt.Errorf("%w: a universal file member runs past the end of the file", ErrNotMachO)
			}
			for _, b := range fat.Arches[:i] {
				if uint64(a.Offset) < uint64(b.Offset)+uint64(b.Size) && uint64(b.Offset) < end {
					return nil, fmt.Errorf("%w: universal file members overlap", ErrNotMachO)
				}
			}
			out = append(out, describe(a.File, data[a.Offset:end]))
		}
		return out, nil
	}
	if !errors.Is(err, macho.ErrNotFat) {
		return nil, fmt.Errorf("%w: %w", ErrNotMachO, err)
	}
	f, err := macho.NewFile(bytes.NewReader(data))
	if err != nil {
		return nil, fmt.Errorf("%w: %w", ErrNotMachO, err)
	}
	defer func() { _ = f.Close() }()
	return []Slice{describe(f, data)}, nil
}

func describe(f *macho.File, data []byte) Slice {
	s := Slice{Arch: archName(f.Cpu, f.SubCpu), Data: data}
	s.UUID, s.HasUUID = fileUUID(f)
	if sec := f.Section("__debug_info"); sec != nil && sec.Seg == "__DWARF" {
		s.HasDWARF = true
	}
	return s
}

// fileUUID reads the LC_UUID load command: cmd and cmdsize, then the 16
// UUID bytes.
func fileUUID(f *macho.File) ([16]byte, bool) {
	var u [16]byte
	for _, l := range f.Loads {
		raw := l.Raw()
		if len(raw) < 24 || f.ByteOrder.Uint32(raw[0:4]) != loadCmdUUID {
			continue
		}
		copy(u[:], raw[8:24])
		return u, true
	}
	return u, false
}

// archName names a CPU type and subtype as Apple tools do.
func archName(cpu macho.Cpu, sub uint32) string {
	const subtypeMask = 0x00ffffff
	switch cpu {
	case macho.CpuArm64:
		if sub&subtypeMask == 2 {
			return "arm64e"
		}
		return "arm64"
	case macho.CpuAmd64:
		if sub&subtypeMask == 8 {
			return "x86_64h"
		}
		return "x86_64"
	case macho.Cpu386:
		return "i386"
	case macho.CpuArm:
		return "arm"
	case macho.CpuPpc:
		return "ppc"
	case macho.CpuPpc64:
		return "ppc64"
	}
	return fmt.Sprintf("cpu%d", uint32(cpu))
}

// FormatUUID returns u in its 8-4-4-4-12 form, upper case, as Apple tools
// print it.
func FormatUUID(u [16]byte) string {
	h := strings.ToUpper(hex.EncodeToString(u[:]))
	return h[0:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:32]
}

// UUIDKey returns u as 32 lower-case hex digits without dashes, the form
// object keys use.
func UUIDKey(u [16]byte) string { return hex.EncodeToString(u[:]) }

// ParseUUID reads a UUID in any case, with or without dashes.
func ParseUUID(s string) ([16]byte, bool) {
	var u [16]byte
	h := strings.ReplaceAll(s, "-", "")
	if len(h) != 32 {
		return u, false
	}
	if _, err := hex.Decode(u[:], []byte(h)); err != nil {
		return u, false
	}
	return u, true
}
