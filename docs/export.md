# The owner's export

A workspace's owner downloads her data from the workspace's page: Export
your data makes a zip in the background (`WorkspaceExportJob`), and its link
appears on that page and, where the install has mail, in her email.

The zip has one folder per assistant, with its instructions, each thread as
Markdown (her words and the assistant's; never what a tool read), each note
and document as a file, and each event and reminder of the assistant's own
calendar as an `.ics` file. A linked calendar is someone else's and stays
out; a calendar that doesn't answer leaves `calendar/not-included.txt`. At
its root, `contacts.csv` lists each outside contact the owner routed to an
assistant (contact, assistant, its folder, when routed), with its header
even when there are none. No
key, password, token or other workspace's data goes in it.

The link is signed (`Workspace::Exportable`): it names that zip and its
owner, needs her signed in, and works for 24 hours. Anyone else, a changed
link, an older zip's link, one past its day, or one from before the
workspace changed owner finds nothing (404). Opening it shows a Download
button, since link previews open links too. The zip itself is removed a day
after it is made (`WorkspaceExportExpiryJob`). Only the owner can ask for
one; a member finds no button and is refused.

She can also text EXPORT (or EXPORTER, for the reply in French) alone to
one of her assistants' numbers, from her confirmed cell (`ApprovalPhone`).
Only a text voip.ms lists back, or Telnyx signed, counts, since a callback's
words could name any number. It starts the same export, once for each text,
and one text tells her where its link goes (`Agent::IncomingText::EXPORTED`),
unless that cell texted STOP. From anyone else, or not read back, the word is
an ordinary text for the thread.

Not included yet: pictures and files sent in a thread, skills and routines.
