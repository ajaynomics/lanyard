# Messages, notes and Telegram posts are now written sealed (EncryptsContent).
# The bodies written as plaintext before are sealed by SealContentBodiesJob,
# every ten minutes (config/recurring.yml), 500 rows at a time: done here, in
# one write during db:prepare, a large install would be locked past the
# deploy's timeout, and a job enqueued here was taken by the old release's
# worker during the rollover, which had no such class. So this does nothing
# now. Until the job finishes, both kinds of row read the same.
#
# No down: the release before reads sealed bodies (ContentEncryptor).
class SealContentBodies < ActiveRecord::Migration[8.2]
  def up
  end

  def down
  end
end
