package main

import (
	"math"
	"math/rand"
	"testing"
)

const (
	rate  = 48000
	size  = 2048
	nbars = 16
)

func newTestAnalyzer() *Analyzer {
	return NewAnalyzer(rate, size, nbars, DefFMin, DefFMax, DefMinDB, DefMaxDB, DefAttack, DefDecay)
}

// feed pushes `frames` samples of a sine at hz and returns the settled bars.
// Several FFT passes, because attack smoothing means one frame is not settled.
func feed(a *Analyzer, hz, amp float64, frames int) []float64 {
	buf := make([]float32, frames)
	for i := range buf {
		buf[i] = float32(amp * math.Sin(2*math.Pi*hz*float64(i)/rate))
	}
	var out []float64
	for i := 0; i < 24; i++ {
		a.Write(buf)
		out = a.Bars()
	}
	return out
}

func loudest(bars []float64) int {
	best := 0
	for i, v := range bars {
		if v > bars[best] {
			best = i
		}
	}
	return best
}

// bandOf reports which bar a frequency should land in, straight from the same
// log spacing the analyzer uses — so the test asserts intent, not an index it
// copied from the implementation's output.
func bandOf(hz float64) int {
	ratio := math.Pow(DefFMax/DefFMin, 1/float64(nbars))
	return int(math.Log(hz/DefFMin) / math.Log(ratio))
}

func TestToneLandsInItsOwnBand(t *testing.T) {
	for _, hz := range []float64{60, 250, 1000, 4000, 9000} {
		a := newTestAnalyzer()
		bars := feed(a, hz, 0.5, size)
		got, want := loudest(bars), bandOf(hz)
		if got < want-1 || got > want+1 {
			t.Errorf("%.0f Hz: loudest bar %d, expected around %d\n%v", hz, got, want, bars)
		}
		if bars[got] < 0.5 {
			t.Errorf("%.0f Hz: peak bar only reached %.3f, too quiet to see", hz, bars[got])
		}
	}
}

// The whole point of log spacing: bass, mid and treble each get their own
// region of the display instead of everything audible piling into bar 15.
func TestBassMidTrebleAreOrdered(t *testing.T) {
	low := loudest(feed(newTestAnalyzer(), 80, 0.5, size))
	mid := loudest(feed(newTestAnalyzer(), 1000, 0.5, size))
	high := loudest(feed(newTestAnalyzer(), 8000, 0.5, size))
	if !(low < mid && mid < high) {
		t.Errorf("bands out of order: 80Hz->%d 1kHz->%d 8kHz->%d", low, mid, high)
	}
	if low > nbars/3 {
		t.Errorf("80 Hz landed at bar %d, expected in the lower third", low)
	}
	if high < nbars*2/3 {
		t.Errorf("8 kHz landed at bar %d, expected in the upper third", high)
	}
}

func TestNeighbouringBandsStayQuiet(t *testing.T) {
	a := newTestAnalyzer()
	bars := feed(a, 1000, 0.5, size)
	peak := loudest(bars)
	for i, v := range bars {
		if i >= peak-1 && i <= peak+1 {
			continue
		}
		if v > bars[peak]*0.6 {
			t.Errorf("bar %d at %.3f is not far enough below the 1kHz peak %.3f", i, v, bars[peak])
		}
	}
}

// "When the audio is silent, the bars should naturally fall toward zero."
func TestSilenceDecaysToZero(t *testing.T) {
	a := newTestAnalyzer()
	bars := feed(a, 1000, 0.5, size)
	if bars[loudest(bars)] < 0.5 {
		t.Fatalf("setup: tone never got loud, %v", bars)
	}

	silence := make([]float32, size)
	var frames int
	for frames = 0; frames < 200; frames++ {
		a.Write(silence)
		bars = a.Bars()
		if allZero(bars) {
			break
		}
	}
	if !allZero(bars) {
		t.Fatalf("still not silent after %d frames: %v", frames, bars)
	}
	if frames < 3 {
		t.Errorf("dropped to zero in %d frames — that is a cut, not a decay", frames)
	}
	if frames > 60 {
		t.Errorf("took %d frames to reach zero — too sluggish to read as silence", frames)
	}
}

// Rise must be quicker than fall, or transients smear and silence snaps.
func TestAttackIsFasterThanDecay(t *testing.T) {
	a := newTestAnalyzer()
	tone := make([]float32, size)
	for i := range tone {
		tone[i] = float32(0.5 * math.Sin(2*math.Pi*1000*float64(i)/rate))
	}
	silence := make([]float32, size)

	var rise int
	for rise = 1; rise <= 100; rise++ {
		a.Write(tone)
		if a.Bars()[loudest(a.Bars())] > 0.4 {
			break
		}
	}
	var fall int
	for fall = 1; fall <= 200; fall++ {
		a.Write(silence)
		if allZero(a.Bars()) {
			break
		}
	}
	if rise >= fall {
		t.Errorf("rise took %d frames, fall %d — attack should be the faster of the two", rise, fall)
	}
}

// Broadband input should light the whole display, which is the check that no
// band is silently empty because its edges collapsed onto the same FFT bin.
func TestNoiseFillsEveryBand(t *testing.T) {
	a := newTestAnalyzer()
	rng := rand.New(rand.NewSource(1))
	buf := make([]float32, size)
	var bars []float64
	for i := 0; i < 24; i++ {
		for j := range buf {
			buf[j] = float32(rng.NormFloat64() * 0.1)
		}
		a.Write(buf)
		bars = a.Bars()
	}
	for i, v := range bars {
		if v <= 0 {
			t.Errorf("bar %d stayed at zero under white noise: %v", i, bars)
		}
	}
}

func TestBarsStayInRange(t *testing.T) {
	a := newTestAnalyzer()
	// Deliberately way past full scale: clipping must not produce >1 or NaN.
	for _, amp := range []float64{0.0001, 1.0, 8.0} {
		bars := feed(a, 500, amp, size)
		for i, v := range bars {
			if math.IsNaN(v) || v < 0 || v > 1 {
				t.Fatalf("amp %.4f bar %d out of range: %v", amp, i, v)
			}
		}
	}
}

// A full-scale tone should read near the top of the display but not peg every
// band — this is what calibrates -mindb/-maxdb.
func TestFullScaleToneNearsTheTop(t *testing.T) {
	bars := feed(newTestAnalyzer(), 1000, 1.0, size)
	if p := bars[loudest(bars)]; p < 0.85 {
		t.Errorf("full-scale tone peaked at only %.3f; maxdb is too generous", p)
	}
}

func TestEdgesAreStrictlyIncreasing(t *testing.T) {
	a := newTestAnalyzer()
	for i := 1; i < len(a.edges); i++ {
		if a.edges[i] <= a.edges[i-1] {
			t.Fatalf("edge %d (%d) does not advance past %d", i, a.edges[i], a.edges[i-1])
		}
	}
}

func allZero(b []float64) bool {
	for _, v := range b {
		if v != 0 {
			return false
		}
	}
	return true
}
