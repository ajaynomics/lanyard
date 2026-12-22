# Flaky tests

Tests skipped because they fail now and then in CI for a reason not yet
found. Each is a quarantine, not a fix: find the cause, fix it, remove the
`skip` and its line here.

Class 1, system tests that acted before the page was settled, was fixed at
its cause in #596: after every action a test waits for the form's answer and
the page it draws, the phone's browser reduces motion as the shared one does,
and a wait that runs out fails saying what it waited for.

A never-settles failure now names what held the page: each busy element by
tag, id and the action or src it waits on, and each frame still loading
(`ActOnSettledPage::HELD`). The rows below read that line at their next
failure.

Rails tests run with work stealing (`ParallelWorkers.apply`), so which
worker runs a test, and what ran before it there, changes from run to run.
A flake report names the run's seed and the worker that failed, so the
order can be read back.

Never wait with `pgrep -f` on a pattern that appears in your own command
line; wait on a pid file or the unit. The wait matches its own shell and
never ends (Dec 10 2026: a CI wait hung this way after its run had passed).

| Test | Symptom | Suspected cause | Next step |
|---|---|---|---|
