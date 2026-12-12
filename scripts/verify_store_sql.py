"""Exercise SQL extracted from the actual Swift store against in-memory synthetic data."""
import pathlib
import re
import sqlite3
s = (pathlib.Path(__file__).resolve().parents[1] / "Sources/WristCore/Store.swift").read_text(encoding="utf8")
items=re.findall(r'"""([\s\S]*?)"""',s)
db=sqlite3.connect(':memory:')
for sql in items:
    if 'CREATE TABLE IF NOT EXISTS' in sql: db.executescript(sql)
upsert=next(x for x in items if "INSERT INTO archive SELECT" in x)
advance=next(x for x in items if 'INSERT INTO device_sequence VALUES' in x)
db.execute(advance,("watch",8))
db.execute(advance,("watch",3))
assert db.execute('select next_sequence from device_sequence').fetchone()==(8,)
db.execute("""insert into decks(id,name,config_json,deck_json,revision) values('1','test','{"version":"test"}','{}',1)""")
db.execute("insert into cards(id,deck_id,queue,type,due,card_json,revision,config_version) values('a','1',0,0,0,'{\"config_version\":\"test\"}',1,'test')")
row=['e','a',1,300,3,750,0,'{}','accepted',None,'e']
for _ in range(2): db.execute(upsert,row)
assert db.execute('select count(*) from eligible_cards').fetchone()==(0,)
assert db.execute('select count(*),sum(duration_ms) from review_history').fetchone()==(1,750)
row[8]='synced_upstream'
db.execute(upsert,row)
assert db.execute('select count(*) from eligible_cards').fetchone()==(1,)
q=next(x for x in items if "FROM selected d JOIN" in x).replace(r"\(requestedRows)","(?,?)")
assert db.execute(q, ('1',1,999)).fetchall()==[('1',1,0)]
print('Store SQL passed: schema, archive dedup, sequence, pending gate, daily limits')

def scalar(statement, args=()):
    return db.execute(statement, args).fetchone()[0]


def embedded(start):
    return next(line.split('"')[1] for line in s.splitlines() if '"'+start in line)


def multiline(start):
    return next(x for x in items if x.strip().startswith(start))


# Apply the real column migration to an older table before installing the view.
old = sqlite3.connect(":memory:")
old.executescript(multiline("CREATE TABLE IF NOT EXISTS meta").replace(", config_version TEXT NOT NULL DEFAULT ''", ""))
old.execute("""INSERT INTO cards(id,deck_id,queue,type,due,card_json,revision)
               VALUES('original','1',0,0,0,'{"config_version":"v4"}',1)""")
old.execute(embedded("ALTER TABLE cards ADD COLUMN config_version"))
old.execute(embedded("UPDATE cards SET config_version"))
old.executescript(multiline("CREATE TABLE IF NOT EXISTS archive"))
assert old.execute("SELECT config_version FROM cards").fetchone() == ("v4",)
old.close()

write_card = embedded("INSERT INTO cards(")
db.execute(write_card, ("a", "1", 1, 1, 12345, None, "{}", 2, "other"))
assert scalar("SELECT count(*) FROM eligible_cards") == 0
db.execute(write_card, ("a", "1", 1, 1, 12345, None, "{}", 3, "test"))
due = multiline("SELECT due FROM eligible_cards")
assert scalar(due, ('["1"]',)) == 12345
assert db.execute(due, ('["2"]',)).fetchone() is None
db.execute("""INSERT INTO review_events VALUES(
    'b','watch',1,'a','{}','{}',1,400,400,0,NULL,NULL,0,NULL,0,400)""")
pending = multiline("SELECT COUNT(*) FROM review_history")
assert scalar(pending) == 1
assert db.execute(q, ('1',1,999)).fetchone() == ('1',2,0)
stats = embedded("SELECT COUNT(*),SUM(CASE WHEN rating=1")
assert db.execute(stats, ("1",1,999)).fetchone()[-2:] == (2,0)
for status in ("conflict", "rejected"):
    db.execute("UPDATE review_events SET status=?", (status,))
    assert scalar(pending) == 1
    assert db.execute(due, ('["1"]',)).fetchone() is None
    assert db.execute(q, ('1',1,999)).fetchone() == ('1',1,0)
    assert db.execute(stats, ("1",1,999)).fetchone()[-2:] == (1,0)
db.execute("UPDATE review_events SET status='synced_upstream'")
assert scalar(pending) == 0 and scalar(due, ('["1"]',)) == 12345
hydrate = multiline("INSERT INTO media(id,media_json,revision,deleted) VALUES(?,?,0,0)")
db.execute(hydrate, ("audio", "{}"))
db.execute("UPDATE media SET verified=1,local_path='ok.mp3',revision=7")
db.execute(hydrate, ("audio", "{}"))
assert db.execute("SELECT verified,local_path,revision FROM media").fetchone() == (1,"ok.mp3",7)
db.execute("UPDATE media SET deleted=1")
db.execute(hydrate, ("audio", "{}"))
assert db.execute("SELECT verified,local_path,revision,deleted FROM media").fetchone() == (0,None,7,0)
db.close()
print("Store SQL passed: legacy migration, config gate, learning timer, conflict budgets, scoped audio")
