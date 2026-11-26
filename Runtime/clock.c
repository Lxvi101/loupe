// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 loupe contributors

// A clock `loupe render --frames` can stop and set. Core Animation, UIKit and
// SwiftUI read the time for their animations from CACurrentMediaTime (SwiftUI
// steps its own animations with it; CA converts layer times through it). While
// frames are captured the runtime pins it to mount time + t, so every kind of
// animation is sampled exactly at t, however long a capture takes. At all
// other times it is the real clock.
#include <QuartzCore/CABase.h>

static double loupe_frozen = -1;

void loupe_clock_set(double t) { loupe_frozen = t; }
void loupe_clock_release(void) { loupe_frozen = -1; }
double loupe_clock_real(void) { return CACurrentMediaTime(); }
double loupe_clock_frozen(void) { return loupe_frozen; }

static CFTimeInterval loupe_media_time(void) {
    return loupe_frozen >= 0 ? loupe_frozen : CACurrentMediaTime();
}

typedef struct { const void *replacement; const void *replacee; } loupe_clock_interpose_t;
__attribute__((used)) static const loupe_clock_interpose_t loupe_clock_interposers[] __attribute__((section("__DATA,__interpose"))) = {
    { (const void *)loupe_media_time, (const void *)CACurrentMediaTime },
};
