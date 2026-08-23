// Core Audio process tap over system output, exposed as a plain C API so the Go
// side never has to speak Objective-C. CATapDescription is an ObjC class, and
// this is the only part of the pipeline that has to be.
#ifndef LUVUS_TAP_H
#define LUVUS_TAP_H

// Starts a global tap of everything the system is playing and begins filling an
// internal ring buffer with mono samples. Returns 0 on success, else an OSStatus.
int tap_start(void);

// Pops up to max mono samples into out. Returns how many were written; 0 means
// nothing new (a silent or idle output device delivers no callbacks at all).
int tap_read(float *out, int max);

// Sample rate the tap is actually running at. Valid after tap_start succeeds.
double tap_rate(void);

// True once the default output device has changed underneath us — the aggregate
// is bound to the old device and will never produce another sample.
int tap_stale(void);

void tap_stop(void);

#endif
