## Engineering principles

The installer overwrites this section. Put project rules under their own
heading.

1. **Prove it, then claim it.** Run the change on the real system. Report what
   you ran, what you saw and what you could not check.
2. **Look at what you built.** Use the running interface with real input at its
   smallest supported size, including empty, long and error states. Unit tests
   do not show that it renders or can be reached.
3. **Reproduce before you fix.** Turn a reported bug into a test that fails
   along the path the user took, then make it pass. A test that passes without
   the fix proves nothing.
4. **Follow the evidence.** Read the real data, logs and earlier decisions
   before you form a theory. Correct a wrong value where it is produced, not
   where it is shown.
5. **Fail loudly.** No silent defaults, swallowed errors or quietly skipped
   steps. Unknown is not zero, and skipped is not passed.
6. **Never weaken a check to make it pass.** Fix the code or data, not the test,
   threshold or hook. If the check is wrong, say so and correct it as its own
   change.
7. **Keep tests off live systems.** Use disposable data. Never write to
   production, message real people or spend money from a test, and make the code
   refuse a live target.
8. **Keep one source of truth.** Look for an existing function, component or
   document before you add one. A fact shown in several places has one owner.
9. **Finish the whole path.** A change is done when a user can find it, use it
   and see the result after a reload, and everything else that uses the changed
   code still works. If that is too big, ship a smaller complete slice.
10. **Merged is not live.** After a release, confirm that the running system
    serves your commit. Before a live change, write down how to check and undo
    it.
11. **Protect what you did not create.** Preserve user data and other people's
    work. Stop only processes you started, by process ID.
12. **Stop when an outside service refuses you.** After one failed login or
    account challenge, tell the owner. Do not retry.
