-- LEFT JOIN tests.  Needs FAMILY / MEMBERS with data (schema in FAMTEST.SQL),
-- with at least one family that has no members.
-- Verified

.PRINT TESTLEFT: LEFT JOIN
.PRINT 1. SELECT * keeps every family: ID NAME TVSHOW, then the six MEMBERS
.PRINT    columns, all NULL for the empty family
SELECT * FROM FAMILY F LEFT JOIN MEMBERS M ON F.ID = M.FAMID;
.PAUSE

.PRINT 2. Only FAMILY columns via F.*, same row count as test 1
SELECT F.* FROM FAMILY F LEFT JOIN MEMBERS M ON F.ID = M.FAMID;
.PAUSE

.PRINT 3. Anti-join on a CHAR column: exactly the empty family
SELECT F.NAME FROM FAMILY AS F LEFT OUTER JOIN MEMBERS AS M ON M.FAMID = F.ID WHERE M.FNAME IS NULL;
.PAUSE

.PRINT 4. Opposite of test 3: families with members, once per member
SELECT F.NAME, M.FNAME FROM FAMILY F LEFT JOIN MEMBERS M ON F.ID = M.FAMID WHERE M.FNAME IS NOT NULL;
.PRINT TESTLEFT done
