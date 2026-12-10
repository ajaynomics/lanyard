# Tenant usernames (local policy only)

A username selects a URL, not an account identity or permission. Normalize
ASCII letters to lowercase. Names allow digits and single interior dashes.
Valid names of 1–4 characters are held for the admin; self-serve accepts
5–30 characters. The classifier keeps existing top-level routes and the
reviewed reserved names held, including the required stripped or folded
spellings. Missing policy data never makes a name eligible.

The only word source in v1 is the licensed English LDNOOBW snapshot named in
[`NOTICE.md`](../NOTICE.md). Default matching uses whole words or phrases at
dash boundaries. A stripped spelling can match the whole name; it cannot
turn a whole-word rule into a substring rule. Leet comparisons allow `0/o`,
`1/i/l`, `3/e`, and `5/s`. Exactly three reviewed entries may match substrings.

The source data, reserved names, and exception list live in an owner-only
server file outside Git. The caller must supply its pinned SHA-256. The JSON
has four nonempty arrays: `ldnoobw`, `reserved_names`, `folded_reservations`,
`substring_exceptions`. The file must be regular, owned by the process user,
and readable only by that user. Loading rejects missing, linked, changed,
or incomplete files without disclosing their contents. Tests use fictional
words; the private proof reports counts only.

`eligible` means only that the policy did not hold the name. It is not
availability. This slice adds no endpoint, user signup, name grant, email or
SMS. An eventual claim must enforce database uniqueness and the 90-day hold
on a released name; names are permanent and reserved grants need an audited
admin action. No public email address.

The eventual three-step flow shows `example.com/`, waits 300 milliseconds before
showing availability, and offers two available suggestions when a name is
taken. Help: “Lowercase letters, numbers and dashes. 5 to 30 characters.”
Invalid: “Use 5 to 30 lowercase letters, numbers or dashes.” Valid short name:
“That name is held. Try another.” Never disclose the reason for a hold.
