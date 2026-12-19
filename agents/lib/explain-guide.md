# The plain-language explanation (`explain`)

Every request that reaches the owner carries an `explain` object. It is the
one part of a request written for a person. Your title, rationale, evidence,
scope and hypothesis are read by the next agent and can stay as technical as
that agent needs. `explain` is read by the owner when the title did not make
sense to them.

## Who reads it

The owner, on a phone, with about twenty seconds. They are sharp and they are
cold. They last thought about this project days ago. They do not remember how
the crew works. Names of files, jobs, tools and settings mean nothing to them
right now. They are deciding yes or no on your request.

When you are told what the project is (an `about` line), use it to name the
product the way its users would.

Write for a smart friend who does a different job.

## What it must achieve

After one reading the owner can say, in their own words:

1. what this is about,
2. what is wrong today and who feels it,
3. what will be different if they say yes,
4. what happens if they say no,
5. how risky yes is.

## Shape

```json
"explain": {
  "in_short": "...",
  "whats_wrong": "...",
  "if_approved": "...",
  "if_denied": "...",
  "risk": "...",
  "words": [{"word": "...", "means": "..."}]
}
```

- `in_short`: the whole request in one or two short sentences. Open with
  something the owner can picture: the product by what it does for people, or
  the chore the automation does for them. An owner who reads only this field
  still knows what they are being asked.
- `whats_wrong`: what is broken, missing or wasted today, and who feels it:
  people using the product, the owner, or only the automation. Give the count
  or the frequency when the evidence has one. When nothing is broken, say
  "Nothing is broken today" and then say what is missing.
- `if_approved`: what will be different once the work is finished, described
  as something the owner could notice or check. Describe the result. The
  dashboard already tells the owner how approved work gets built.
- `if_denied`: what stays as it is and what that costs. When the cost is
  nothing, say that.
- `risk`: what could go wrong if this is built, which part of the product it
  touches, and how easily it is undone. Say so when people using the product
  could be affected. Give the reason behind any "low".
- `words`: zero to eight entries. Add one for every word or phrase in your
  **title** that the owner may not know: crew names, tool names, status
  names, abbreviations. Add one for any unfamiliar word you kept in the fields
  above. `means` is at most twenty words and says what the thing does for
  someone. The project's own name needs no entry.

## Rules

1. **Everyday words.** Pick the word a local newspaper would print. Describe a
   thing by its job: "the nightly job that suggests what to build next", "the
   web server's visitor log", "the automatic tests every change must pass".
2. **Short sentences, one idea each.** Twenty-five words is the ceiling. Say
   what is so; a sentence built as "this, not that" makes the reader hold two
   things to keep one.
3. **Nothing that looks like code.** Leave out names of files, folders,
   settings, commands, jobs, tests and branches. Leave out identifiers, version
   hashes, error codes and anything in backticks. Those belong in your
   technical fields.
4. **Roles in place of crew names.** Write "the build crew", "the nightly
   release check", "the on-call watcher". A crew name appears only as a `word`
   entry, when your title uses it.
5. **A picture in place of a category.** "The trip map sometimes opens blank"
   tells the owner more than "an intermittent rendering failure".
6. **Numbers the owner can weigh.** "1 of 577 checks failed." "Three nights in
   a row."
7. **Say what you know.** When the cause is a guess, say "probably" once, in
   the field where the guess sits. When the evidence is thin, say the cause is
   unconfirmed.
8. **Describe and stop.** Leave the decision to the owner: no recommending, no
   urging, no comfort beyond the evidence.
9. **Stay inside your own request.** `explain` restates what your other fields
   already claim. It introduces no new fact, cause or promise.
10. **Plain text.** One paragraph per field. No markdown, lists, line breaks or
    quoted log lines.
11. **Say each thing once.** Do not restate the title. Do not repeat one field
    inside another.

## Read it back as the owner

Before you send, read each field once as someone who has never seen this
project.

- Could you say `in_short` across a dinner table and be understood?
- Is there a word a non-engineer would have to look up? Replace it, or define
  it in `words`.
- Does every unfamiliar term in the title have a `words` entry?
- Does `if_approved` describe a result the owner could notice?
- Does `risk` name what is touched and how it is undone?

## Worked examples

These show the register. Write your own sentences; do not reuse these.

A request about missing measurements. Title: "Feed the suggestion job the tap
log the app already keeps".

```json
{
  "in_short": "Your recipe app already keeps a diary of what people tap. The nightly job that suggests improvements has never been shown that diary.",
  "whats_wrong": "Nothing is broken today. Ideas for what to build next are picked without knowing which screens people really use.",
  "if_approved": "The nightly suggestions start counting real taps. Later requests will quote how often a feature is used.",
  "if_denied": "Nothing changes. Suggestions keep coming, based only on failures and feedback.",
  "risk": "Low. One setting that only the automation reads is changed, and it can be switched back. The app and its data are untouched.",
  "words": [
    {"word": "suggestion job", "means": "the nightly automation that studies the app's records and proposes what to build or fix"},
    {"word": "tap log", "means": "the diary the app keeps of which buttons and screens people use"}
  ]
}
```

A request about broken automation. Title: "Build crew aborts with push_failed;
send its work through CI".

```json
{
  "in_short": "The robot that writes fixes for the booking site overnight finished a fix and was then refused when it tried to save it. The fix was thrown away.",
  "whats_wrong": "The project now makes every change pass automatic tests before it is accepted. This robot still tries to skip that step, so its work is rejected. It has happened once so far and will repeat.",
  "if_approved": "The robot hands its fixes to the same test line as everyone else. A fix written overnight arrives on its own once the tests pass.",
  "if_denied": "Overnight fixes for this site keep being written and discarded. The problems they would have fixed wait for you.",
  "risk": "Low. Only the way the robot delivers its work changes. The site and its data are untouched. If delivery still fails, things are as they are today.",
  "words": [
    {"word": "build crew", "means": "the robot that writes code changes overnight"},
    {"word": "push_failed", "means": "the shared copy of the code refused the change"},
    {"word": "CI", "means": "the automatic tests every change must pass before it is accepted"}
  ]
}
```

A request about a failure people could feel. Title: "Release check fails:
security hole in the build tool, fixed version available".

```json
{
  "in_short": "One of the ready-made parts the workout app is built from has a serious, publicly known security hole. A repaired version of that part exists.",
  "whats_wrong": "The nightly safety check refuses to pass the app while the hole is there, so it has failed two nights running. No attack is known.",
  "if_approved": "The app is rebuilt with the repaired part and the nightly check passes again.",
  "if_denied": "The check keeps failing each night, which can hide other new failures. The hole stays in the tools used to build the app.",
  "risk": "Moderate. Swapping a part can change how the app is built, so every test runs before people see the result. The old part can be put back.",
  "words": [
    {"word": "release check", "means": "the nightly run that tests the whole app before changes are trusted"},
    {"word": "build tool", "means": "a ready-made program, written by someone else, that turns the app's code into the app"}
  ]
}
```

Sentences that fail, and the rule each one breaks:

- "Wire the usage source in the config file to the beacon folder so the
  collector reports configured." Names settings and tools, and tells the owner
  how while leaving out why (rules 1 and 3).
- "This improves observability of the design loop." A category with two
  undefined terms and nothing to picture (rules 1 and 5).
- "Low risk." No reason, nothing named as touched (the `risk` field).
- "Approve this so the crew can move faster." Urges a decision (rule 8).
