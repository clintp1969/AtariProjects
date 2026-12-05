-- Function tests (scratch table FT).
-- Verified

.PRINT TESTFN: scalar functions and ||
DROP TABLE IF EXISTS FT;
CREATE TABLE FT (ID INT AUTO, S CHAR(12), N INT, R REAL);
INSERT INTO FT VALUES (NULL, 'Hello', -7, 2.5);
INSERT INTO FT VALUES (NULL, 'world', 12, -3.456);
INSERT INTO FT VALUES (NULL, NULL, NULL, NULL);

.PRINT LEN UPPER LOWER: 5 HELLO hello / 5 WORLD world / NULLs
SELECT LEN(S), UPPER(S), LOWER(S) FROM FT;
.PRINT LENGTH is the same as LEN
SELECT LENGTH(S) FROM FT WHERE ID = 1;
.PAUSE

.PRINT SUBSTR: ell, llo, empty, empty, H
SELECT SUBSTR(S, 2, 3), SUBSTR(S, 3), SUBSTR(S, 9), SUBSTR(S, 2, 0), SUBSTR(S, 1, 1) FROM FT WHERE ID = 1;
.PRINT ASC and CHR: 72 and A, then NULL for CHR(300)
SELECT ASC(S), CHR(65), CHR(300) FROM FT WHERE ID = 1;
.PAUSE

.PRINT ABS: 7 2.5 / 12 3.456 / NULL NULL
SELECT ABS(N), ABS(R) FROM FT;
.PRINT ROUND: 3 2.5 / -3 -3.46 (halves away from zero, INT stays INT)
SELECT ROUND(R), ROUND(R, 2) FROM FT WHERE ID < 3;
.PAUSE

.PRINT COALESCE: the NULL row gives none, 0 and 9.9
SELECT COALESCE(S, 'none'), COALESCE(N, 0), COALESCE(R, NULL, 9.9) FROM FT;
.PRINT || with numbers converted: Hello-7, world12, NULL
SELECT S || N FROM FT;
SELECT 'ID=' || ID || ' R=' || R AS TXT FROM FT WHERE ID = 2;
.PAUSE

.PRINT In WHERE and UPDATE: 1 rows, then 1 rows updated, then HELLO!
SELECT S FROM FT WHERE UPPER(S) = 'HELLO';
UPDATE FT SET S = UPPER(S) || '!' WHERE ID = 1;
SELECT S FROM FT WHERE ID = 1;
.PAUSE

.PRINT INVERSE: text and numbers in reverse video, the NULL row stays NULL
SELECT INVERSE(S), INVERSE(N), 'R=' || INVERSE(R) FROM FT;
.PRINT INVERSE to a file: INVTEST.TXT on H1: must hold plain text
SELECT INVERSE(S) AS INV FROM FT INTO OUTFILE('INVTEST.TXT', TEXT);
.PAUSE

.PRINT RAND: a different value 0-1 on every row (run twice: new values)
SELECT ID, RAND() AS R1, RAND() * 100 AS R100 FROM FT;
.PRINT Dice: whole numbers 1-6
SELECT ID, ROUND(RAND() * 6 + 0.5) AS DIE FROM FT;
.PRINT RAND in WHERE: about half the rows each run (0 to 3 rows)
SELECT ID FROM FT WHERE RAND() < 0.5;

.PRINT Last: RAND(1) must give a syntax error
.PRINT [not run] SELECT RAND(1);

DROP TABLE FT;
.PRINT TESTFN done
