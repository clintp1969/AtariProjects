-- Expressions in the SELECT list.  Needs FAMILY / MEMBERS with data.
-- Header for an expression is its text (spaces dropped, max 10 chars) or its alias.
-- Verified

.PRINT TESTEXPR: expressions in the SELECT list
.PRINT 1. REAL arithmetic, header AGE*2
SELECT FNAME, AGE, AGE*2 FROM MEMBERS;
.PAUSE

.PRINT 2. AS alias, header DBL
SELECT FNAME, AGE * 2 AS DBL FROM MEMBERS;
.PAUSE

.PRINT 3. Bare alias (no AS), header NEXTYR
SELECT FNAME, AGE + 1 NEXTYR FROM MEMBERS;
.PAUSE

.PRINT 4. INT arithmetic stays INT
SELECT FAMID, FAMID * 10 + 1 FROM MEMBERS;
.PAUSE

.PRINT 5. A comparison is INT 1/0 (NULL where AGE is NULL)
SELECT FNAME, AGE >= 18 AS ADULTQ FROM MEMBERS;
.PAUSE

.PRINT 6. Plain CHAR columns renamed FIRST and LAST
SELECT FNAME AS FIRST, LNAME AS LAST FROM MEMBERS;
.PAUSE

.PRINT 7. Literals on every row: X, 3 (7/2 INT), 3.5 (7.0/2 REAL)
SELECT 'X', 7/2, 7.0/2 FROM MEMBERS;
.PAUSE

.PRINT 8. NULL propagates through arithmetic
SELECT FNAME, AGE * 2 FROM MEMBERS WHERE AGE IS NULL;
.PAUSE

.PRINT 9. Expressions over a join
SELECT F.TVSHOW, M.FNAME, M.AGE / 2 AS HALF FROM FAMILY F JOIN MEMBERS M ON F.ID = M.FAMID;
.PRINT TESTEXPR done
