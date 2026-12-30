// Package fec implements systematic Reed-Solomon erasure coding over GF(256)
// with primitive polynomial 0x11d and generator 2, exactly matching the Swift
// implementation in mac/LanCast/Net/FECCodec.swift.
//
// Matrix construction (see DESIGN.md §4):
//
//	V[i][j] = gf_pow(byte(i), j), i in [0, K+M), j in [0, K)
//	G = V * inverse(V[0:K, 0:K])   (K+M x K, first K rows are identity)
//
// Parity p: parity[p] = XOR_j gf_mul(G[K+p][j], data[j]).
// A trailing group with k_g < K data shards is padded with implicit zero
// shards: columns j >= k_g contribute zero, so the same G rows are used.
package fec

import "errors"

const (
	// PrimPoly is the primitive polynomial x^8+x^4+x^3+x^2+1.
	PrimPoly = 0x11d
	// PrimGenerator is the multiplicative generator of GF(256).
	PrimGenerator = 2
	// MaxShards is the maximum K+M supported by GF(256).
	MaxShards = 255
)

var (
	expTable [512]byte
	logTable [256]byte
)

func init() {
	x := 1
	for i := 0; i < 255; i++ {
		expTable[i] = byte(x)
		logTable[x] = byte(i)
		x <<= 1
		if x&0x100 != 0 {
			x ^= PrimPoly
		}
	}
	for i := 255; i < 512; i++ {
		expTable[i] = expTable[i-255]
	}
	logTable[0] = 0 // unused; Mul/Div handle zero explicitly
}

// Mul returns a*b in GF(256).
func Mul(a, b byte) byte {
	if a == 0 || b == 0 {
		return 0
	}
	return expTable[int(logTable[a])+int(logTable[b])]
}

// Div returns a/b in GF(256). Returns 0 for a==0; b==0 yields 0 (caller must
// avoid dividing by zero in elimination).
func Div(a, b byte) byte {
	if a == 0 || b == 0 {
		return 0
	}
	return expTable[int(logTable[a])+255-int(logTable[b])]
}

// Pow returns x^n in GF(256) with the 0^0 == 1 convention.
func Pow(x byte, n int) byte {
	if n == 0 {
		return 1
	}
	if x == 0 {
		return 0
	}
	return expTable[(int(logTable[x])*n)%255]
}

// Inv returns the multiplicative inverse of a (a != 0).
func Inv(a byte) byte {
	if a == 0 {
		return 0
	}
	return expTable[255-int(logTable[a])]
}

// Matrix is a row-major GF(256) matrix.
type Matrix struct {
	Rows, Cols int
	Data       []byte
}

func NewMatrix(rows, cols int) *Matrix {
	return &Matrix{Rows: rows, Cols: cols, Data: make([]byte, rows*cols)}
}

func (m *Matrix) At(r, c int) byte      { return m.Data[r*m.Cols+c] }
func (m *Matrix) Set(r, c int, v byte)  { m.Data[r*m.Cols+c] = v }
func (m *Matrix) Row(r int) []byte      { return m.Data[r*m.Cols : (r+1)*m.Cols] }

// Vandermonde returns the (k+m) x k evaluation matrix V[i][j] = i^j.
func Vandermonde(k, m int) *Matrix {
	v := NewMatrix(k+m, k)
	for i := 0; i < k+m; i++ {
		for j := 0; j < k; j++ {
			v.Set(i, j, Pow(byte(i), j))
		}
	}
	return v
}

// Invert returns the inverse of a square matrix using Gauss-Jordan elimination
// over GF(256). Returns an error if the matrix is singular.
func Invert(a *Matrix) (*Matrix, error) {
	if a.Rows != a.Cols {
		return nil, errors.New("fec: matrix is not square")
	}
	n := a.Rows
	aug := NewMatrix(n, 2*n)
	for r := 0; r < n; r++ {
		copy(aug.Data[r*2*n:r*2*n+n], a.Row(r))
		aug.Set(r, n+r, 1)
	}
	for col := 0; col < n; col++ {
		pivot := -1
		for r := col; r < n; r++ {
			if aug.At(r, col) != 0 {
				pivot = r
				break
			}
		}
		if pivot < 0 {
			return nil, errors.New("fec: singular matrix")
		}
		if pivot != col {
			for c := 0; c < 2*n; c++ {
				x, y := aug.At(col, c), aug.At(pivot, c)
				aug.Set(col, c, y)
				aug.Set(pivot, c, x)
			}
		}
		inv := Inv(aug.At(col, col))
		for c := 0; c < 2*n; c++ {
			aug.Set(col, c, Mul(aug.At(col, c), inv))
		}
		for r := 0; r < n; r++ {
			if r == col {
				continue
			}
			f := aug.At(r, col)
			if f == 0 {
				continue
			}
			for c := 0; c < 2*n; c++ {
				aug.Set(r, c, aug.At(r, c)^Mul(f, aug.At(col, c)))
			}
		}
	}
	out := NewMatrix(n, n)
	for r := 0; r < n; r++ {
		copy(out.Data[r*n:(r+1)*n], aug.Data[r*2*n+n:r*2*n+2*n])
	}
	return out, nil
}

// MulMatrix multiplies two GF(256) matrices.
func MulMatrix(a, b *Matrix) (*Matrix, error) {
	if a.Cols != b.Rows {
		return nil, errors.New("fec: matrix dimension mismatch")
	}
	out := NewMatrix(a.Rows, b.Cols)
	for i := 0; i < a.Rows; i++ {
		for j := 0; j < b.Cols; j++ {
			var s byte
			for k := 0; k < a.Cols; k++ {
				s ^= Mul(a.At(i, k), b.At(k, j))
			}
			out.Set(i, j, s)
		}
	}
	return out, nil
}

// Generator caches the systematic generator matrix for (k, m).
type Generator struct {
	K, M int
	G    *Matrix // (K+M) x K
}

var genCache = map[[2]int]*Generator{}

// NewGenerator builds (and caches) the systematic generator matrix for K data
// and M parity shards. Requires 1 <= K, 0 <= M, K+M <= 255.
func NewGenerator(k, m int) (*Generator, error) {
	if k < 1 || m < 0 || k+m > MaxShards {
		return nil, errors.New("fec: invalid K/M")
	}
	key := [2]int{k, m}
	if g, ok := genCache[key]; ok {
		return g, nil
	}
	v := Vandermonde(k, m)
	top := NewMatrix(k, k)
	for r := 0; r < k; r++ {
		copy(top.Row(r), v.Row(r))
	}
	inv, err := Invert(top)
	if err != nil {
		return nil, err
	}
	g, err := MulMatrix(v, inv)
	if err != nil {
		return nil, err
	}
	gen := &Generator{K: k, M: m, G: g}
	genCache[key] = gen
	return gen, nil
}

// Encode computes m parity shards for k data shards (each len(shardSize)).
// Shards shorter than shardSize are treated as zero-padded.
func (g *Generator) Encode(data [][]byte, shardSize int) [][]byte {
	k := g.K
	parity := make([][]byte, g.M)
	for p := 0; p < g.M; p++ {
		out := make([]byte, shardSize)
		row := g.G.Row(k + p)
		for j := 0; j < k && j < len(data); j++ {
			coef := row[j]
			if coef == 0 {
				continue
			}
			src := data[j]
			n := len(src)
			if n > shardSize {
				n = shardSize
			}
			for i := 0; i < n; i++ {
				out[i] ^= Mul(coef, src[i])
			}
		}
		parity[p] = out
	}
	return parity
}

// EncodeGroup encodes a possibly short trailing group of kAct data shards
// (kAct <= K) using the first kAct columns of the generator rows. The result
// is identical to padding with zero shards up to K.
func (g *Generator) EncodeGroup(data [][]byte, shardSize int) [][]byte {
	return g.Encode(data, shardSize)
}

// Recover reconstructs the kAct original data shards of one group from any
// kAct of its received shards. shards maps shard index -> bytes of length
// shardSize:
//
//	indices 0..kAct-1           : data shards
//	indices kAct..kAct+m-1      : parity shards (row K+(idx-kAct) of G)
//
// It returns data shards [0..kAct-1]. If all data shards are already present
// they are returned as-is. Returns an error when fewer than kAct shards are
// supplied or the system is singular (should not happen for Vandermonde).
func (g *Generator) Recover(kAct int, m int, shards map[int][]byte, shardSize int) ([][]byte, error) {
	if kAct < 1 || kAct > g.K {
		return nil, errors.New("fec: invalid kAct")
	}
	// Fast path: all data present.
	allData := true
	for j := 0; j < kAct; j++ {
		b, ok := shards[j]
		if !ok || len(b) < shardSize {
			allData = false
			break
		}
	}
	if allData {
		out := make([][]byte, kAct)
		for j := 0; j < kAct; j++ {
			out[j] = shards[j][:shardSize]
		}
		return out, nil
	}
	// Collect the available shard indices in a deterministic order (data first
	// then parity) and take the first kAct of them.
	type slot struct {
		idx int
		row []byte
		buf []byte
	}
	var avail []slot
	for j := 0; j < kAct; j++ {
		if b, ok := shards[j]; ok && len(b) >= shardSize {
			avail = append(avail, slot{idx: j, row: g.G.Row(j), buf: b[:shardSize]})
		}
	}
	for p := 0; p < m && len(avail) < kAct; p++ {
		idx := kAct + p
		if b, ok := shards[idx]; ok && len(b) >= shardSize {
			avail = append(avail, slot{idx: idx, row: g.G.Row(g.K + p), buf: b[:shardSize]})
		}
	}
	if len(avail) < kAct {
		return nil, errors.New("fec: not enough shards to recover")
	}
	avail = avail[:kAct]
	// Build augmented matrix [A | B] with kAct rows: A row = G row restricted
	// to the first kAct columns; B row = received shard bytes.
	n := kAct
	a := make([][]byte, n)
	b := make([][]byte, n)
	for i := 0; i < n; i++ {
		row := make([]byte, n)
		copy(row, avail[i].row[:n])
		a[i] = row
		b[i] = append([]byte(nil), avail[i].buf...)
	}
	// Gauss-Jordan elimination on [A | B]; after A becomes identity, B holds
	// the kAct original data shards.
	for col := 0; col < n; col++ {
		pivot := -1
		for r := col; r < n; r++ {
			if a[r][col] != 0 {
				pivot = r
				break
			}
		}
		if pivot < 0 {
			return nil, errors.New("fec: singular recovery matrix")
		}
		if pivot != col {
			a[col], a[pivot] = a[pivot], a[col]
			b[col], b[pivot] = b[pivot], b[col]
		}
		inv := Inv(a[col][col])
		if inv != 1 {
			for c := col; c < n; c++ {
				a[col][c] = Mul(a[col][c], inv)
			}
			for i := 0; i < shardSize; i++ {
				b[col][i] = Mul(b[col][i], inv)
			}
		}
		for r := 0; r < n; r++ {
			if r == col {
				continue
			}
			f := a[r][col]
			if f == 0 {
				continue
			}
			for c := col; c < n; c++ {
				a[r][c] ^= Mul(f, a[col][c])
			}
			br, bc := b[r], b[col]
			for i := 0; i < shardSize; i++ {
				br[i] ^= Mul(f, bc[i])
			}
		}
	}
	out := make([][]byte, kAct)
	for j := 0; j < kAct; j++ {
		out[j] = b[j]
	}
	return out, nil
}
