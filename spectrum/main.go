// spectrum — captures whatever macOS is playing and prints its frequency
// spectrum as normalized bar values, one frame per line, forever.
//
//	$ spectrum -bars 16 -fps 15
//	0.000 0.113 0.402 0.771 0.884 0.612 0.331 0.208 ...
//
// Nothing here knows how the bars get drawn; media.pl reads these lines and
// renders them. Keeping capture and analysis out of the UI process is also what
// lets the FFT run at its own cadence.
package main

/*
#cgo CFLAGS: -x objective-c -fobjc-arc -mmacosx-version-min=14.4
#cgo LDFLAGS: -framework Foundation -framework CoreAudio -framework AudioToolbox
#include "tap.h"
*/
import "C"

import (
	"bufio"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"
	"unsafe"
)

func main() {
	bars := flag.Int("bars", 16, "number of output bars")
	fps := flag.Int("fps", 15, "frames emitted per second")
	size := flag.Int("fft", 2048, "FFT window in samples (power of two)")
	fMin := flag.Float64("fmin", DefFMin, "lowest frequency in Hz")
	fMax := flag.Float64("fmax", DefFMax, "highest frequency in Hz")
	minDB := flag.Float64("mindb", DefMinDB, "dB mapped to 0.0")
	maxDB := flag.Float64("maxdb", DefMaxDB, "dB mapped to 1.0")
	attack := flag.Float64("attack", DefAttack, "rise smoothing, 0..1 (1 = instant)")
	decay := flag.Float64("decay", DefDecay, "fall smoothing, 0..1 (0 = instant)")
	probe := flag.Bool("probe", false, "capture briefly, report whether real audio arrived, exit")
	flag.Parse()

	if *size&(*size-1) != 0 || *size < 256 {
		fmt.Fprintln(os.Stderr, "fft size must be a power of two >= 256")
		os.Exit(2)
	}

	if st := C.tap_start(); st != 0 {
		fmt.Fprintf(os.Stderr, "cannot tap system audio (OSStatus %d)\n", int(st))
		os.Exit(3)
	}
	defer C.tap_stop()

	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP)
	go func() { <-stop; C.tap_stop(); os.Exit(0) }()

	rate := float64(C.tap_rate())
	if *probe {
		runProbe(rate)
		return
	}

	an := NewAnalyzer(rate, *size, *bars, *fMin, *fMax, *minDB, *maxDB, *attack, *decay)
	buf := make([]float32, 1<<14)
	out := bufio.NewWriter(os.Stdout)
	tick := time.NewTicker(time.Second / time.Duration(*fps))
	defer tick.Stop()

	var line strings.Builder
	for range tick.C {
		// A changed default output device leaves the aggregate bound to the old
		// one, silent forever. Exiting lets the watcher respawn us onto the new
		// device rather than showing a spectrum frozen at zero.
		if C.tap_stale() != 0 {
			fmt.Fprintln(os.Stderr, "default output device changed; restarting")
			C.tap_stop()
			os.Exit(4)
		}
		for {
			n := int(C.tap_read((*C.float)(unsafe.Pointer(&buf[0])), C.int(len(buf))))
			if n == 0 {
				break
			}
			an.Write(buf[:n])
			if n < len(buf) {
				break
			}
		}
		line.Reset()
		for i, v := range an.Bars() {
			if i > 0 {
				line.WriteByte(' ')
			}
			fmt.Fprintf(&line, "%.3f", v)
		}
		line.WriteByte('\n')
		if _, err := out.WriteString(line.String()); err != nil {
			return
		}
		// The reader wants every frame as it happens, so no buffering games.
		if out.Flush() != nil {
			return
		}
	}
}

// runProbe answers the only question the self-check needs: does real, non-silent
// audio actually reach us on this machine?
func runProbe(rate float64) {
	buf := make([]float32, 1<<14)
	var total int
	var peak float32
	deadline := time.Now().Add(1500 * time.Millisecond)
	for time.Now().Before(deadline) {
		n := int(C.tap_read((*C.float)(unsafe.Pointer(&buf[0])), C.int(len(buf))))
		for i := 0; i < n; i++ {
			v := buf[i]
			if v < 0 {
				v = -v
			}
			if v > peak {
				peak = v
			}
		}
		total += n
		time.Sleep(20 * time.Millisecond)
	}
	fmt.Printf("rate=%.0f samples=%d peak=%.4f\n", rate, total, peak)
	if total == 0 {
		fmt.Println("no samples — is anything playing?")
		os.Exit(1)
	}
}
