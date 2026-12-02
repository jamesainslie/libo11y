package dsym

import (
	"bytes"
	"debug/macho"
	"encoding/binary"
	"fmt"
)

// checkLayout reads the headers of a thin or universal Mach-O file
// before debug/macho does, and refuses one that would cost debug/macho
// far more than its size: a universal file of more than maxSlices
// members, or members that overlap or run past the end; and, in any
// thin file or member, a second symbol or dynamic symbol table, symbol
// names that are longer in all than the file, or relocations that are.
// debug/macho reads every member, table and relocation, and copies each
// symbol's name, as it opens a file. Data that is not Mach-O passes, for
// debug/macho to refuse.
func checkLayout(data []byte) error {
	if len(data) < 8 || binary.BigEndian.Uint32(data) != macho.MagicFat {
		return checkThin(data)
	}
	n := binary.BigEndian.Uint32(data[4:])
	if n > maxSlices {
		return fmt.Errorf("%w: a universal file of %d members, more than %d", ErrNotMachO, n, maxSlices)
	}
	const archSize = 20
	if uint64(len(data)) < 8+uint64(n)*archSize {
		return nil // debug/macho refuses the short header
	}
	type member struct{ off, end uint64 }
	members := make([]member, 0, n)
	for i := range n {
		a := data[8+i*archSize:]
		off := uint64(binary.BigEndian.Uint32(a[8:]))
		end := off + uint64(binary.BigEndian.Uint32(a[12:]))
		if end > uint64(len(data)) {
			return fmt.Errorf("%w: a universal file member runs past the end of the file", ErrNotMachO)
		}
		for _, b := range members {
			if off < b.end && b.off < end {
				return fmt.Errorf("%w: universal file members overlap", ErrNotMachO)
			}
		}
		members = append(members, member{off, end})
		if err := checkThin(data[off:end]); err != nil {
			return err
		}
	}
	return nil
}

// Load commands checkThin reads, beyond those debug/macho names.
const (
	loadCmdSegment   = 0x1
	loadCmdSegment64 = 0x19
)

// checkThin is checkLayout for a thin file.
func checkThin(data []byte) error {
	if len(data) < 28 {
		return nil
	}
	var bo binary.ByteOrder = binary.LittleEndian
	magic := bo.Uint32(data)
	if magic&^1 != macho.Magic32&^1 {
		bo = binary.BigEndian
		if magic = bo.Uint32(data); magic&^1 != macho.Magic32&^1 {
			return nil
		}
	}
	hdr, nlist := 28, 12
	if magic == macho.Magic64 {
		hdr, nlist = 32, 16
	}
	ncmds, size := bo.Uint32(data[16:]), uint64(bo.Uint32(data[20:]))
	if uint64(len(data)) < uint64(hdr)+size {
		return nil
	}
	cmds := data[hdr : uint64(hdr)+size]
	refuse := func(what string) error {
		return fmt.Errorf("%w: %s", ErrNotMachO, what)
	}
	file := uint64(len(data))
	var symtabs, dysymtabs int
	var relocs uint64
	for range ncmds {
		if len(cmds) < 8 {
			return nil
		}
		cmd, n := bo.Uint32(cmds), bo.Uint32(cmds[4:])
		if n < 8 || uint64(n) > uint64(len(cmds)) {
			return nil
		}
		c := cmds[:n]
		cmds = cmds[n:]
		switch cmd {
		case uint32(macho.LoadCmdSymtab):
			if symtabs++; symtabs > 1 {
				return refuse("more than one symbol table")
			}
			if len(c) < 24 {
				return nil
			}
			if err := checkNames(data, bo, nlist, bo.Uint32(c[8:]), bo.Uint32(c[12:]), bo.Uint32(c[16:]), bo.Uint32(c[20:])); err != nil {
				return err
			}
		case uint32(macho.LoadCmdDysymtab):
			if dysymtabs++; dysymtabs > 1 {
				return refuse("more than one dynamic symbol table")
			}
		case loadCmdSegment, loadCmdSegment64:
			// The section count and, in each section header, the
			// relocations' count.
			nsectAt, first, sect, nrelocAt := 48, 56, 68, 44
			if cmd == loadCmdSegment64 {
				nsectAt, first, sect, nrelocAt = 64, 72, 80, 60
			}
			if len(c) < first {
				return nil
			}
			for i := range uint64(bo.Uint32(c[nsectAt:])) {
				at := uint64(first) + i*uint64(sect)
				if at+uint64(sect) > uint64(len(c)) {
					return nil
				}
				if relocs += 8 * uint64(bo.Uint32(c[at+uint64(nrelocAt):])); relocs > file {
					return refuse("relocations longer in all than the file")
				}
			}
		}
	}
	return nil
}

// checkNames refuses a symbol table whose symbols' names, which
// debug/macho copies one by one from the string table, are longer in all
// than the file. It stops reading once they are, so it reads at most
// about twice the file.
func checkNames(data []byte, bo binary.ByteOrder, nlist int, symoff, nsyms, stroff, strsize uint32) error {
	file := uint64(len(data))
	symEnd := uint64(symoff) + uint64(nsyms)*uint64(nlist)
	strEnd := uint64(stroff) + uint64(strsize)
	if symEnd > file || strEnd > file {
		return nil // debug/macho refuses a table past the end
	}
	strs := data[stroff:strEnd]
	var total uint64
	for i := range uint64(nsyms) {
		strx := uint64(bo.Uint32(data[uint64(symoff)+i*uint64(nlist):]))
		if strx >= uint64(len(strs)) {
			continue
		}
		name := strs[strx:]
		if j := bytes.IndexByte(name, 0); j >= 0 {
			name = name[:j]
		}
		if total += uint64(len(name)); total > file {
			return fmt.Errorf("%w: symbol names longer in all than the file", ErrNotMachO)
		}
	}
	return nil
}
