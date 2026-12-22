require "open3"

# Chrome keeps its shared memory in /dev/shm, or in /tmp when told
# --disable-dev-shm-usage. A CI container's /dev/shm was 64 MB, too small for
# Chrome, so the flag; but in CI /tmp is on the disk the jobs contend for. With
# room for Chrome in /dev/shm the flag is left off and that memory stays off the
# disk. The suite's workers each run a Chrome at once, so it needs room for
# every one of them.
module ChromeSharedMemory
  ENOUGH = 512 * 1024 * 1024

  def self.arguments(bytes = size, workers: 1) = room?(bytes, workers:) ? [] : [ "--disable-dev-shm-usage" ]

  def self.room?(bytes = size, workers: 1) = bytes >= ENOUGH * workers

  def self.size(path = "/dev/shm")
    output, status = Open3.capture2e("df", "-Pk", path)
    raise "df -Pk #{path} failed (exit #{status.exitstatus}): #{output.strip}" unless status.success?

    row = output.lines[1] or raise "df -Pk #{path} returned no size row: #{output.strip}"
    row.split[1].to_i * 1024
  end
end
