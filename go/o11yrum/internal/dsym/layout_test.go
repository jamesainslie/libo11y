package dsym

import (
	"context"
	"debug/macho"
	"encoding/binary"
	"errors"
	"testing"
)

var le = binary.LittleEndian

// machO64 builds a little-endian 64-bit Mach-O dSYM of the given load
// commands, followed by tail. Offsets into tail start at tailAt(cmds).
func machO64(tail []byte, cmds ...[]byte) []byte {
	var lc []byte
	for _, c := range cmds {
		lc = append(lc, c...)
	}
	h := make([]byte, 32)
	le.PutUint32(h[0:], macho.Magic64)
	le.PutUint32(h[4:], uint32(macho.CpuArm64))
	le.PutUint32(h[12:], 0xa) // MH_DSYM
	le.PutUint32(h[16:], uint32(len(cmds)))
	le.PutUint32(h[20:], uint32(len(lc)))
	return append(append(h, lc...), tail...)
}

// tailAt is where machO64's tail starts.
func tailAt(cmds ...[]byte) uint32 {
	n := 32
	for _, c := range cmds {
		n += len(c)
	}
	return uint32(n)
}

func symtabCmd(symoff, nsyms, stroff, strsize uint32) []byte {
	c := make([]byte, 24)
	for i, v := range []uint32{uint32(macho.LoadCmdSymtab), 24, symoff, nsyms, stroff, strsize} {
		le.PutUint32(c[4*i:], v)
	}
	return c
}

func dysymtabCmd(indirectOff, nindirect uint32) []byte {
	c := make([]byte, 80)
	le.PutUint32(c[0:], uint32(macho.LoadCmdDysymtab))
	le.PutUint32(c[4:], 80)
	le.PutUint32(c[56:], indirectOff)
	le.PutUint32(c[60:], nindirect)
	return c
}

// segment64 is an LC_SEGMENT_64 named __DATA whose sections each have
// nreloc relocations at reloff.
func segment64(sections int, reloff, nreloc uint32) []byte {
	c := make([]byte, 72+80*sections)
	le.PutUint32(c[0:], uint32(macho.LoadCmdSegment64))
	le.PutUint32(c[4:], uint32(len(c)))
	copy(c[8:], "__DATA")
	le.PutUint32(c[64:], uint32(sections))
	for i := range sections {
		s := c[72+80*i:]
		copy(s, "__data")
		s[6] = byte('0' + i)
		copy(s[16:], "__DATA")
		le.PutUint32(s[56:], reloff)
		le.PutUint32(s[60:], nreloc)
	}
	return c
}

// TestSlicesRefusesTablesReadManyTimes checks a file whose symbol,
// dynamic symbol or relocation tables debug/macho would read or copy
// more times over than the file holds is refused before debug/macho
// reads it. Each of these costs a few bytes of load command and a read
// of up to the whole file, or a copy of the string table per symbol.
func TestSlicesRefusesTablesReadManyTimes(t *testing.T) {
	const tail = 4096
	zeros := make([]byte, tail)
	noNUL := make([]byte, tail)
	for i := range noNUL {
		noNUL[i] = 'a'
	}
	sym := symtabCmd(0, 0, 0, 0)
	at := tailAt(sym, sym)
	symsAt := tailAt(sym)
	dysymAt := tailAt(sym, dysymtabCmd(0, 0), dysymtabCmd(0, 0))
	// 64 symbols, each naming the start of a 3 KiB string with no NUL.
	names := append(make([]byte, 64*16), noNUL[:3072]...)
	cases := map[string][]byte{
		"two symbol tables": machO64(zeros,
			symtabCmd(0, 0, at, tail), symtabCmd(0, 0, at, tail)),
		"symbol names longer than the file": machO64(names,
			symtabCmd(symsAt, 64, symsAt+64*16, 3072)),
		"two dynamic symbol tables": machO64(zeros,
			sym, dysymtabCmd(dysymAt, tail/4), dysymtabCmd(dysymAt, tail/4)),
		"relocations longer than the file": machO64(zeros,
			segment64(2, tailAt(segment64(2, 0, 0)), tail/8)),
	}
	for name, raw := range cases {
		t.Run(name, func(t *testing.T) {
			if _, err := Slices(raw); !errors.Is(err, ErrNotMachO) {
				t.Fatalf("Slices: err %v, want ErrNotMachO", err)
			}
			if _, err := Slices(fatOf(t, raw, 1)); !errors.Is(err, ErrNotMachO) {
				t.Fatalf("Slices of a universal file: err %v, want ErrNotMachO", err)
			}
			if _, err := Build(context.Background(), raw, 0); !errors.Is(err, ErrNotMachO) {
				t.Fatalf("Build: err %v, want ErrNotMachO", err)
			}
		})
	}
	// One of each, inside the file, is a file debug/macho reads.
	ok := machO64(names, symtabCmd(symsAt, 64, symsAt+64*16, 3072))
	ok[symsAt+64*16+10] = 0
	if _, err := Slices(ok); err != nil {
		t.Fatalf("names that fit the file: %v", err)
	}
}

// TestSlicesRefusesManyMembersBeforeParsing checks a universal file of
// more members than maxSlices is refused before debug/macho parses any
// member: each member it parses costs that member's size.
func TestSlicesRefusesManyMembersBeforeParsing(t *testing.T) {
	raw := fatOf(t, readFixture(t, "crash-arm64.dwarf"), 512)
	allocs := testing.AllocsPerRun(1, func() {
		if _, err := Slices(raw); !errors.Is(err, ErrNotMachO) {
			t.Fatalf("err %v", err)
		}
	})
	if allocs > 100 {
		t.Fatalf("%.0f allocations to refuse 512 members", allocs)
	}
}
