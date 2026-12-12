"""Reproduce the difference between Anki's log clock and scheduler clock."""
import time
from anki.collection import Collection
from anki.scheduler.v3 import CardAnswer


def test_backdating_does_not_move_the_scheduler_clock(tmp_path):
    col = Collection(str(tmp_path / "clock.anki2"))
    try:
        col.set_config("fsrs", True)
        for i in range(4):
            note = col.new_note(col.models.current())
            note.fields[:2] = [f"Synthetic {i}", "合成测试"]
            col.add_note(note, 1)
        assert col.sched.get_queued_cards().new_count == 4
        for cid, rating, age in zip(col.find_cards(""),
                [CardAnswer.AGAIN, CardAnswer.HARD, CardAnswer.GOOD, CardAnswer.EASY],
                [0, 3600, 86400, 604800], strict=True):
            before = int(time.time())
            stamp = (before-age)*1000 + rating
            card = col.get_card(cid)
            card.start_timer()
            answer = col.sched.build_answer(card=card, states=col._backend.get_scheduling_states(cid),
                                            rating=rating)
            answer.answered_at_millis = stamp
            answer.milliseconds_taken = 1400
            col.sched.answer_card(answer)
            card = col.get_card(cid)
            assert col.db.all("SELECT id,ease,time FROM revlog WHERE cid=?",cid) == [[stamp, rating+1, 1400]]
            assert card.memory_state.stability > 0 and card.reps == 1
            if rating != CardAnswer.EASY:
                assert card.type == card.queue == 1
                assert card.due > before  # even after a full day of delay
            else:
                assert card.type == card.queue == 2
                assert card.due == col.sched.today + card.ivl  # not seven days earlier
    finally:
        col.close()
