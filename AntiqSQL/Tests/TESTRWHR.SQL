-- REAL in WHERE.  Needs FAMILY / MEMBERS with data (MEMBERS.AGE is REAL).
-- Tests marked "same as" must return the same row count.
-- Verified

.PRINT TESTRWHR: REAL values in WHERE
.PRINT 1. REAL column vs INT literal (18 promoted to REAL)
SELECT FNAME, AGE FROM MEMBERS WHERE AGE > 18;
.PAUSE

.PRINT 2. Same as 1, with a REAL literal
SELECT FNAME, AGE FROM MEMBERS WHERE AGE > 18.0;
.PAUSE

.PRINT 3. Fractional literal: AGE < 12.5
SELECT FNAME, AGE FROM MEMBERS WHERE AGE < 12.5;
.PAUSE

.PRINT 4. Equality across types: an AGE stored as 40 or 40.0
SELECT FNAME, AGE FROM MEMBERS WHERE AGE = 40;
.PAUSE

.PRINT 5. Arithmetic gives REAL. Same as 1
SELECT FNAME, AGE FROM MEMBERS WHERE AGE * 2 > 36;
.PAUSE

.PRINT 6. Unary minus on REAL. Same as 1
SELECT FNAME, AGE FROM MEMBERS WHERE -AGE < -18;
.PAUSE

.PRINT 7. Members with no age recorded
SELECT FNAME FROM MEMBERS WHERE AGE IS NULL;
.PAUSE

.PRINT 8. INT / INT stays INT (7/2 = 3): every row
SELECT FNAME FROM MEMBERS WHERE 7 / 2 = 3;
.PAUSE

.PRINT 9. A REAL makes it REAL (7.0/2 = 3.5): every row
SELECT FNAME FROM MEMBERS WHERE 7.0 / 2 = 3.5;
.PAUSE

.PRINT 10. REAL in a join WHERE: adults with their show
SELECT F.TVSHOW, M.FNAME, M.AGE FROM FAMILY F JOIN MEMBERS M ON F.ID = M.FAMID WHERE M.AGE >= 18;
.PRINT TESTRWHR done
