package fec

import (
	"bytes"
	"encoding/hex"
	"encoding/json"
	"math/rand"
	"os"
	"path/filepath"
	"testing"
)

func TestGFProperties(t *testing.T) {
	if PrimGenerator != 2 || PrimPoly != 0x11d {
		t.Fatal("wrong field constants")
	}
	if expTable[0] != 1 || expTable[1] != 2 {
		t.Fatalf("exp table start: %d %d", expTable[0], expTable[1])
	}
	// exp/log roundtrip and inverse property for all non-zero elements.
	for a := 1; a < 256; a++ {
		inv := Inv(byte(a))
		if Mul(byte(a), inv) != 1 {
			t.Fatalf("inv failed for %d", a)
		}
		if Div(byte(a), byte(a)) != 1 {
			t.Fatalf("div failed for %d", a)
		}
	}
	if Pow(0, 0) != 1 {
		t.Fatal("0^0 must be 1")
	}
	if Pow(0, 3) != 0 || Pow(5, 0) != 1 {
		t.Fatal("pow edge cases")
	}
	if Mul(0, 5) != 0 || Div(0, 5) != 0 {
		t.Fatal("zero rules")
	}
	// Distributivity sample.
	r := rand.New(rand.NewSource(1))
	for i := 0; i < 1000; i++ {
		a, b, c := byte(r.Intn(256)), byte(r.Intn(256)), byte(r.Intn(256))
		if Mul(a, b^c) != Mul(a, b)^Mul(a, c) {
			t.Fatal("distributivity")
		}
	}
}

func TestGeneratorSystematic(t *testing.T) {
	for _, km := range [][2]int{{4, 2}, {12, 2}, {12, 3}, {12, 5}, {20, 4}} {
		g, err := NewGenerator(km[0], km[1])
		if err != nil {
			t.Fatal(err)
		}
		for i := 0; i < km[0]; i++ {
			for j := 0; j < km[0]; j++ {
				want := byte(0)
				if i == j {
					want = 1
				}
				if g.G.At(i, j) != want {
					t.Fatalf("G[%d][%d] = %d want %d for %v", i, j, g.G.At(i, j), want, km)
				}
			}
		}
	}
}

func TestEncodeRecoverAllErasures(t *testing.T) {
	r := rand.New(rand.NewSource(42))
	for _, tc := range []struct{ k, m, kAct int }{{4, 2, 4}, {12, 2, 12}, {12, 3, 12}, {12, 2, 4}, {7, 3, 1}, {20, 4, 20}} {
		g, err := NewGenerator(tc.k, tc.m)
		if err != nil {
			t.Fatal(err)
		}
		const size = 1336
		data := make([][]byte, tc.kAct)
		for j := range data {
			data[j] = make([]byte, size)
			r.Read(data[j])
		}
		par := g.EncodeGroup(data, size)
		if len(par) != tc.m {
			t.Fatalf("parity count %d", len(par))
		}
		// Every single erasure and several multi-erasures up to m.
		for trial := 0; trial < 60; trial++ {
			// Pick nErase <= m data shards to erase.
			nErase := 1 + r.Intn(tc.m)
			if nErase > tc.kAct {
				nErase = tc.kAct
			}
			perm := r.Perm(tc.kAct)
			erased := make(map[int]bool)
			for i := 0; i < nErase; i++ {
				erased[perm[i]] = true
			}
			shards := map[int][]byte{}
			for j := 0; j < tc.kAct; j++ {
				if !erased[j] {
					shards[j] = data[j]
				}
			}
			// Supply nErase parity shards.
			for p := 0; p < nErase; p++ {
				shards[tc.kAct+p] = par[p]
			}
			rec, err := g.Recover(tc.kAct, tc.m, shards, size)
			if err != nil {
				t.Fatalf("recover %v erase %v: %v", tc, erased, err)
			}
			for j := 0; j < tc.kAct; j++ {
				if !bytes.Equal(rec[j], data[j]) {
					t.Fatalf("recovered shard %d mismatch (%v erase %v)", j, tc, erased)
				}
			}
		}
		// Too few shards must error.
		if _, err := g.Recover(tc.kAct, tc.m, map[int][]byte{}, size); err == nil {
			t.Fatal("expected error with no shards")
		}
	}
}

type vectors struct {
	FEC []struct {
		Name      string   `json:"name"`
		K         int      `json:"k"`
		M         int      `json:"m"`
		KAct      int      `json:"kAct"`
		ShardSize int      `json:"shardSize"`
		Data      []string `json:"data"`
		Parity    []string `json:"parity"`
		Erase     []int    `json:"erase"`
		Recovered []string `json:"recovered"`
	} `json:"fec"`
}

func TestGoldenVectors(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "..", "testdata", "protocol_vectors.json"))
	if err != nil {
		t.Fatal(err)
	}
	var v vectors
	if err := json.Unmarshal(raw, &v); err != nil {
		t.Fatal(err)
	}
	if len(v.FEC) < 4 {
		t.Fatalf("expected >=4 fec vectors, got %d", len(v.FEC))
	}
	for _, tc := range v.FEC {
		g, err := NewGenerator(tc.K, tc.M)
		if err != nil {
			t.Fatal(err)
		}
		data := make([][]byte, tc.KAct)
		for i, h := range tc.Data {
			data[i], _ = hex.DecodeString(h)
		}
		par := g.EncodeGroup(data, tc.ShardSize)
		for p := range par {
			want, _ := hex.DecodeString(tc.Parity[p])
			if !bytes.Equal(par[p], want) {
				t.Fatalf("%s: parity %d mismatch", tc.Name, p)
			}
		}
		// Recover from the recorded erasure set.
		erased := map[int]bool{}
		for _, e := range tc.Erase {
			erased[e] = true
		}
		shards := map[int][]byte{}
		for j := 0; j < tc.KAct; j++ {
			if !erased[j] {
				shards[j] = data[j]
			}
		}
		for p := 0; p < len(tc.Erase); p++ {
			shards[tc.KAct+p] = par[p]
		}
		rec, err := g.Recover(tc.KAct, tc.M, shards, tc.ShardSize)
		if err != nil {
			t.Fatalf("%s: recover: %v", tc.Name, err)
		}
		for i, e := range tc.Erase {
			want, _ := hex.DecodeString(tc.Recovered[i])
			if !bytes.Equal(rec[e], want) {
				t.Fatalf("%s: recovered shard %d mismatch", tc.Name, e)
			}
		}
	}
}
