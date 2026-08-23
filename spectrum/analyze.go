package main

import "math"

// Tuning defaults, in one place so the CLI flags and the tests cannot drift
// apart. Calibrated against real playback: peaks reach the top of a 3-row stack
// while the median sits mid-stack, so all three rows carry information.
const (
	DefFMin   = 40.0
	DefFMax   = 16000.0
	DefMinDB  = -62.0
	DefMaxDB  = -26.0
	DefAttack = 0.55
	DefDecay  = 0.80
)

// Analyzer turns a stream of mono samples into N normalized bar magnitudes.
// It holds no opinion about how those bars are drawn — the renderer is a
// different process entirely.
type Analyzer struct {
	rate    float64
	size    int       // FFT length, a power of two
	window  []float64 // Hann, precomputed
	ring    []float64 // most recent `size` samples
	pos     int
	filled  int
	re, im  []float64
	edges   []int     // bin index bounds, one more than the bar count
	gain    []float64 // per-band tilt, compensating music's falling spectrum
	bars    []float64 // smoothed output, 0..1
	minDB   float64
	maxDB   float64
	attack  float64
	decay   float64
	bitrev  []int
	cos, sn []float64
}

func NewAnalyzer(rate float64, size, nbars int, fMin, fMax, minDB, maxDB, attack, decay float64) *Analyzer {
	a := &Analyzer{
		rate: rate, size: size,
		window: make([]float64, size),
		ring:   make([]float64, size),
		re:     make([]float64, size),
		im:     make([]float64, size),
		bars:   make([]float64, nbars),
		minDB:  minDB, maxDB: maxDB, attack: attack, decay: decay,
	}

	// Hann: the standard choice for spectral display — modest leakage, cheap.
	for i := range a.window {
		a.window[i] = 0.5 - 0.5*math.Cos(2*math.Pi*float64(i)/float64(size-1))
	}

	// Logarithmic band edges. Equal *ratio* per bar is what makes bass, mid and
	// treble occupy comparable widths; equal Hz per bar would give 15 of 16 bars
	// to treble nobody can hear separately.
	a.edges = make([]int, nbars+1)
	a.gain = make([]float64, nbars)
	binHz := rate / float64(size)
	ratio := math.Pow(fMax/fMin, 1/float64(nbars))
	for i := 0; i <= nbars; i++ {
		f := fMin * math.Pow(ratio, float64(i))
		b := int(math.Round(f / binHz))
		if b < 1 {
			b = 1
		}
		if b > size/2 {
			b = size / 2
		}
		// Never let two adjacent edges collapse: the low bands are narrower than
		// one bin, and an empty band would read as permanent silence.
		if i > 0 && b <= a.edges[i-1] {
			b = a.edges[i-1] + 1
		}
		a.edges[i] = b
	}
	for i := 0; i < nbars; i++ {
		centre := math.Sqrt(fMin*math.Pow(ratio, float64(i)) * fMin * math.Pow(ratio, float64(i+1)))
		// ~+3 dB per octave above 200 Hz: recorded music sheds roughly that much
		// energy per octave, so without it every treble bar sits on the floor.
		a.gain[i] = math.Max(0, 3*math.Log2(math.Max(centre, 200)/200))
	}

	a.planFFT()
	return a
}

// Write appends samples. Only the most recent `size` are ever used.
func (a *Analyzer) Write(samples []float32) {
	for _, s := range samples {
		a.ring[a.pos] = float64(s)
		a.pos = (a.pos + 1) % a.size
		if a.filled < a.size {
			a.filled++
		}
	}
}

// Bars runs one FFT over the current window and returns the smoothed bands.
// Call it at whatever rate the renderer needs; the audio thread is unaffected.
func (a *Analyzer) Bars() []float64 {
	if a.filled < a.size {
		// Not enough audio yet — decay rather than show a half-window artefact.
		a.applyTargets(nil)
		return a.bars
	}

	for i := 0; i < a.size; i++ {
		a.re[i] = a.ring[(a.pos+i)%a.size] * a.window[i]
		a.im[i] = 0
	}
	a.fft()

	targets := make([]float64, len(a.bars))
	for i := range a.bars {
		lo, hi := a.edges[i], a.edges[i+1]
		// Mean power across the band, then back to amplitude: louder than a plain
		// mean of magnitudes for a band with one strong bin, which is what a
		// musical note actually looks like.
		var power float64
		for b := lo; b < hi; b++ {
			power += a.re[b]*a.re[b] + a.im[b]*a.im[b]
		}
		power /= float64(hi - lo)
		mag := math.Sqrt(power) / float64(a.size/2)

		db := 20*math.Log10(mag+1e-12) + a.gain[i]
		v := (db - a.minDB) / (a.maxDB - a.minDB)
		targets[i] = math.Max(0, math.Min(1, v))
	}
	a.applyTargets(targets)
	return a.bars
}

// Fast to rise, slower to fall: transients stay legible and silence glides to
// zero instead of snapping. Both ends are still driven purely by the FFT.
func (a *Analyzer) applyTargets(targets []float64) {
	for i := range a.bars {
		t := 0.0
		if targets != nil {
			t = targets[i]
		}
		if t > a.bars[i] {
			a.bars[i] += (t - a.bars[i]) * a.attack
		} else {
			a.bars[i] = t + (a.bars[i]-t)*a.decay
		}
		if a.bars[i] < 1e-4 {
			a.bars[i] = 0
		}
	}
}

// --- radix-2 Cooley-Tukey, iterative, no dependencies -----------------------

func (a *Analyzer) planFFT() {
	n := a.size
	a.bitrev = make([]int, n)
	bits := 0
	for 1<<bits < n {
		bits++
	}
	for i := 0; i < n; i++ {
		r := 0
		for b := 0; b < bits; b++ {
			if i&(1<<b) != 0 {
				r |= 1 << (bits - 1 - b)
			}
		}
		a.bitrev[i] = r
	}
	a.cos = make([]float64, n/2)
	a.sn = make([]float64, n/2)
	for i := 0; i < n/2; i++ {
		a.cos[i] = math.Cos(-2 * math.Pi * float64(i) / float64(n))
		a.sn[i] = math.Sin(-2 * math.Pi * float64(i) / float64(n))
	}
}

func (a *Analyzer) fft() {
	n := a.size
	for i := 0; i < n; i++ {
		if j := a.bitrev[i]; j > i {
			a.re[i], a.re[j] = a.re[j], a.re[i]
			a.im[i], a.im[j] = a.im[j], a.im[i]
		}
	}
	for length := 2; length <= n; length <<= 1 {
		step := n / length
		half := length / 2
		for i := 0; i < n; i += length {
			for j, k := 0, 0; j < half; j, k = j+1, k+step {
				c, s := a.cos[k], a.sn[k]
				xr, xi := a.re[i+j+half], a.im[i+j+half]
				tr := xr*c - xi*s
				ti := xr*s + xi*c
				a.re[i+j+half] = a.re[i+j] - tr
				a.im[i+j+half] = a.im[i+j] - ti
				a.re[i+j] += tr
				a.im[i+j] += ti
			}
		}
	}
}
