-- INNER / LEFT JOIN tests.  Needs FAMILY / MEMBERS with data (schema in FAMTEST.SQL).
-- Verified

.PRINT TESTJOIN: INNER and LEFT JOIN
.PRINT 1. Every family; the empty one appears once with NULL MEMBERS columns
SELECT F.NAME, M.FNAME, M.RELATION FROM FAMILY F LEFT JOIN MEMBERS M ON F.ID = M.FAMID;
.PAUSE

.PRINT 2. Families with no members: exactly the empty family
SELECT F.NAME, F.TVSHOW FROM FAMILY F LEFT JOIN MEMBERS M ON F.ID = M.FAMID WHERE M.FAMID IS NULL;
.PAUSE

.PRINT 3. INNER JOIN: the empty family disappears (test 1 rows minus one)
SELECT F.NAME, M.FNAME FROM FAMILY F JOIN MEMBERS M ON F.ID = M.FAMID;
.PAUSE

.PRINT 4. WHERE after the join: the empty family drops out (M.ADULT is NULL)
SELECT F.NAME, M.FNAME FROM FAMILY F LEFT JOIN MEMBERS M ON F.ID = M.FAMID WHERE M.ADULT = 'Y';
.PAUSE

.PRINT 5. Other direction: every member (NULL show if FAMID has no family)
SELECT M.FNAME, M.LNAME, F.TVSHOW FROM MEMBERS M LEFT OUTER JOIN FAMILY F ON M.FAMID = F.ID;
.PRINT TESTJOIN done
