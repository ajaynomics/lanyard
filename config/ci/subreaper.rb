if RUBY_PLATFORM.include?("linux")
  # Reparent orphaned descendants of steps (e.g. a chromedriver or chromium
  # surviving Tests: System after bin/rails exits) to bin/ci so the
  # browsers-still-alive step sees them in this run's process tree without
  # scanning unrelated browsers on a shared host.
  require "fiddle"
  prctl = Fiddle::Function.new(
    Fiddle.dlopen(nil)["prctl"],
    [ Fiddle::TYPE_INT, Fiddle::TYPE_ULONG, Fiddle::TYPE_ULONG, Fiddle::TYPE_ULONG, Fiddle::TYPE_ULONG ],
    Fiddle::TYPE_INT
  )
  abort "prctl(PR_SET_CHILD_SUBREAPER) failed" unless prctl.call(36, 1, 0, 0, 0) == 0
end
