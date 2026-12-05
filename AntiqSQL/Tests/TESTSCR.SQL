-- Meta-commands inside a .LOAD script.  The '.' must be the first character.
-- Needs MEMBERS to exist.
-- Verified

.PRINT TESTSCR: meta-commands in a script
.PRINT 1. Expect a table list next
.SCHEMA
.PAUSE

.PRINT 2. Expect the MEMBERS schema next
.SCHEMA MEMBERS
.PAUSE

.PRINT 3. Expect 1 rows returned
SELECT COUNT(*) FROM MEMBERS;
.PRINT 4. Semicolons are plain text in a meta line; this is still one line
.PAUSE

.PRINT 5. A nested .LOAD must fail (NO NESTED .LOAD) and stop the script
.PAUSE
.LOAD H1:TESTLEFT.SQL
.PRINT FAIL: this line should never print
