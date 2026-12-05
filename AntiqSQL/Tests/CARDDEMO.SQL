-- Creates a deck of cards, and draws two random hands
-- Demos several SQL functions
-- Verified
DROP TABLE IF EXISTS SUIT;
CREATE TABLE suit (id INT AUTO, name CHAR(8), sym CHAR(1));
INSERT INTO suit VALUES (NULL, 'Hearts', 'H');  -- values can't be expressions
UPDATE suit SET sym = CHR(0) WHERE id = 1;
INSERT INTO suit SELECT NULL, 'Clubs',    CHR(16)  FROM suit WHERE id = 1;
INSERT INTO suit SELECT NULL, 'Diamonds', CHR(96)  FROM suit WHERE id = 1;
INSERT INTO suit SELECT NULL, 'Spades',   CHR(123) FROM suit WHERE id = 1;

DROP TABLE IF EXISTS RANK;
CREATE TABLE RANK (id INT AUTO, name CHAR(8), rank CHAR(2));
INSERT INTO RANK VALUES (NULL, 'Two',   '2');
INSERT INTO RANK VALUES (NULL, 'Three', '3');
INSERT INTO RANK VALUES (NULL, 'Four',  '4');
INSERT INTO RANK VALUES (NULL, 'Five',  '5');
INSERT INTO RANK VALUES (NULL, 'Six',   '6');
INSERT INTO RANK VALUES (NULL, 'Seven', '7');
INSERT INTO RANK VALUES (NULL, 'Eight', '8');
INSERT INTO RANK VALUES (NULL, 'Nine',  '9');
INSERT INTO RANK VALUES (NULL, 'Ten',   '10');
INSERT INTO RANK VALUES (NULL, 'Jack',  'J');
INSERT INTO RANK VALUES (NULL, 'Queen', 'Q');
INSERT INTO RANK VALUES (NULL, 'King',  'K');
INSERT INTO RANK VALUES (NULL, 'Ace',   'A');

DROP TABLE IF EXISTS DECK;
CREATE TABLE DECK AS SELECT  r.rank || s.sym AS card, r.name || ' of ' || s.name AS description FROM rank r CROSS JOIN suit s;

.PRINT A Random 5-card hand
DROP TABLE IF EXISTS hand1;
CREATE TABLE hand1 AS 
   SELECT card, description, RAND() AS r 
   FROM DECK 
   ORDER BY r 
   LIMIT 5;

DROP TABLE IF EXISTS hand2;
CREATE TABLE hand2 AS
   SELECT d.card, d.description, RAND() AS r
   FROM DECK d
   LEFT JOIN hand1 h ON d.card = h.card
   WHERE h.card IS NULL
   ORDER BY r
   LIMIT 5;

.PRINT === PLAYER 1 ===
SELECT card, description FROM hand1;
.PRINT === PLAYER 2 ===
SELECT card, description FROM hand2;

DROP TABLE HAND1;
DROP TABLE HAND2;
DROP TABLE DECK;
DROP TABLE SUIT;
DROP TABLE RANK;

