-- CROSS JOIN tests.  Needs FAMILY / MEMBERS with data (schema in FAMTEST.SQL).
-- Verified

.PRINT TESTCROS: CROSS JOIN, every FAMILY row with every MEMBERS row
.PRINT 1. Every pairing: rows = families x members
SELECT F.NAME, M.FNAME FROM FAMILY F CROSS JOIN MEMBERS M;
.PAUSE

.PRINT 2. Filtered on the key = the INNER JOIN (same rows as TESTJOIN 3)
SELECT F.NAME, M.FNAME FROM FAMILY F CROSS JOIN MEMBERS M WHERE F.ID = M.FAMID;
.PAUSE

.PRINT 3. No aliases: every family with every non-adult
SELECT FAMILY.NAME, MEMBERS.FNAME FROM FAMILY CROSS JOIN MEMBERS WHERE MEMBERS.ADULT = 'N';
.PAUSE

.PRINT 4. Member with a family that is NOT theirs: rows = test 1 minus test 2
SELECT F.NAME, M.FNAME FROM FAMILY F CROSS JOIN MEMBERS M WHERE F.ID <> M.FAMID;
.PRINT TESTCROS done
