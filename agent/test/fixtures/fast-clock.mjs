// Loaded with --import into a process under test: its Date.now runs
// FAST_CLOCK_SCALE times faster than the real clock, so a bound of minutes
// passes in seconds. Only Date.now: timers still wait in real time.
const scale = Number(process.env.FAST_CLOCK_SCALE);
if (!(scale > 1)) throw new Error('fast-clock: FAST_CLOCK_SCALE must be above 1');
const real = Date.now, start = real();
Date.now = () => start + (real() - start) * scale;
