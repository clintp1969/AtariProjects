.PRINT =======================================
.PRINT     ANTIQSQL v1.0 - QUICK REFERENCE
.PRINT =======================================
.PRINT
.PRINT SHELL META-COMMANDS (No ';'):
.PRINT  .SCHEMA [tbl]  List tables or cols
.PRINT  .LOAD file     Run SQL script file
.PRINT  .IMPORT f tbl  Append CSV to tbl
.PRINT  .VACUUM tbl    Reclaim deleted rows
.PRINT  .DRIVE [dev]   Data drive (D1:/H1:)
.PRINT  .TEMP [dev]    Sort drive (D8: RAM)
.PRINT  .PAGE          Toggle screen paging
.PRINT  .TOKENS        Toggle token debug
.PRINT  .PRINT text    Print text line
.PRINT  .PAUSE         Wait for RETURN key
.PRINT  .QUIT          Stop script / to DOS
.PRINT
.PAUSE
.PRINT DATA TYPES & LIMITS:
.PRINT  INT       16-bit (-32768..32767)
.PRINT  INT AUTO  Auto-increment key
.PRINT  REAL      Atari 6-byte BCD float
.PRINT  CHAR(n)   String up to n (n<=254)
.PRINT  Limits:   15 cols/tbl, 255B/row,
.PRINT            254 chars/line, 62 toks
.PRINT
.PRINT TABLE DEFINITION (DDL):
.PRINT  CREATE TABLE [IF NOT EXISTS] t (
.PRINT    id INT AUTO, name CHAR(12),
.PRINT    score REAL);
.PRINT  CREATE TABLE t AS SELECT ...;
.PRINT  DROP TABLE [IF EXISTS] t;
.PRINT
.PAUSE
.PRINT DATA MANIPULATION (DML):
.PRINT  INSERT INTO t VALUES (NULL,'A',1.5);
.PRINT  INSERT INTO t (name) VALUES ('B');
.PRINT  INSERT INTO t SELECT ...;
.PRINT    (LAST_ID() or LAST_ID(tbl) in
.PRINT     VALUES gets last AUTO key)
.PRINT  UPDATE t SET x=x+1 WHERE id=1;
.PRINT  UPDATE t1 SET a=t2.b FROM t2 ON k=k;
.PRINT  DELETE FROM t WHERE id=1;
.PRINT
.PAUSE
.PRINT QUERIES (SELECT):
.PRINT  SELECT [DISTINCT] cols|* FROM t1
.PRINT   [INNER|LEFT|RIGHT|CROSS JOIN t2
.PRINT    ON t1.k = t2.k]
.PRINT   [WHERE cond] [GROUP BY col]
.PRINT   [ORDER BY col [ASC|DESC]] [LIMIT n]
.PRINT   [INTO OUTFILE('f', TEXT|CSV)];
.PRINT
.PRINT  Note: ORDER BY keys must be in
.PRINT  SELECT list (name, alias, or #).
.PRINT  Press ESC anytime to stop output.
.PRINT
.PAUSE
.PRINT OPERATORS & FUNCTIONS:
.PRINT  Math/Cmp: + - * / = <> != < > <= >=
.PRINT  Logic:    AND OR NOT IS [NOT] NULL
.PRINT  Text:     LIKE (% _ wildcards), ||
.PRINT  Aggs:     COUNT(*) COUNT SUM AVG
.PRINT            MIN MAX
.PRINT  Scalar:   COALESCE LEN LENGTH UPPER
.PRINT            LOWER SUBSTR ABS ROUND
.PRINT            CHR ASC INVERSE RAND()
.PRINT
.PRINT =======================================
.PRINT  End of Help - Type SQL or .QUIT
.PRINT =======================================
