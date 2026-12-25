import pytest

from murmurs_store import MurmurStore


@pytest.fixture
def store(tmp_path):
    return MurmurStore(tmp_path, tmp_path / "murmurs.sqlite")


def phone_item(text):
    return {"id": "m_phone_1", "ts": "2026-01-02T10:00:00+00:00", "device": "iphone", "polished_text": text}


def test_edit_on_this_mac_survives_the_next_peer_sync(store):
    assert store.import_murmur(phone_item("old text"), origin="peer") == "inserted"
    store.update_murmur_text("m_phone_1", "my edit", meta_patch={"edited": True})

    assert store.import_murmur(phone_item("old text"), origin="peer") == "skip"
    assert store.get_murmur("m_phone_1")["polished_text"] == "my edit"


def test_peer_changes_still_arrive_without_a_local_edit(store):
    store.import_murmur(phone_item("old text"), origin="peer")
    assert store.import_murmur(phone_item("new text"), origin="peer") == "updated"


def test_peer_delete_wins_over_a_local_edit(store):
    store.import_murmur(phone_item("old text"), origin="peer")
    store.update_murmur_text("m_phone_1", "my edit", meta_patch={"edited": True})
    assert store.import_murmur({**phone_item("old text"), "deleted": True}, origin="peer") == "deleted"


def test_deleted_murmur_cannot_be_edited_and_is_listed_as_tombstone(store):
    murmur = store.create_murmur(raw_verbatim="a thought")
    store.delete_murmur(murmur["id"])

    assert store.update_murmur_text(murmur["id"], "too late") is None
    assert store.list_murmurs()["total"] == 0
    listed = store.list_murmurs(include_deleted=True)
    assert [(item["id"], item["deleted"]) for item in listed["items"]] == [(murmur["id"], True)]


def test_client_id_dedups_across_time_window_and_after_edit(store):
    first = store.create_murmur(
        raw_verbatim="initial thought",
        polished_text="initial thought",
        ts="2026-01-02T10:00:00+08:00",
        meta={"client_id": "cid-100"},
        dedup_window_sec=120.0,
    )
    store.update_murmur_text(first["id"], "edited thought", meta_patch={"edited": True})

    retry = store.create_murmur(
        raw_verbatim="initial thought",
        polished_text="initial thought",
        ts="2026-01-02T11:30:00+08:00",
        meta={"client_id": "cid-100"},
        dedup_window_sec=120.0,
    )
    assert retry["id"] == first["id"]
    assert retry["polished_text"] == "edited thought"
    assert retry["meta"]["edited"] is True
    assert store.list_murmurs()["total"] == 1


def test_deleted_client_id_is_not_resurrected_on_retry(store):
    created = store.create_murmur(
        raw_verbatim="temporary note",
        ts="2026-01-02T10:00:00+08:00",
        meta={"client_id": "cid-del-1"},
    )
    store.delete_murmur(created["id"])

    retry = store.create_murmur(
        raw_verbatim="temporary note",
        ts="2026-01-02T10:15:00+08:00",
        meta={"client_id": "cid-del-1"},
    )
    assert retry["id"] == created["id"]
    assert retry["deleted"] is True
    assert store.list_murmurs()["total"] == 0
    assert len(store.list_murmurs(include_deleted=True)["items"]) == 1


def test_sync_signature_changes_when_old_page_murmur_is_edited_or_deleted(store):
    old = store.create_murmur(raw_verbatim="oldest thought", ts="2026-01-02T10:00:00+08:00")
    store.create_murmur(raw_verbatim="middle thought", ts="2026-01-02T10:05:00+08:00")
    newest = store.create_murmur(raw_verbatim="newest thought", ts="2026-01-02T10:10:00+08:00")

    page1 = store.list_murmurs(limit=1, offset=0)
    assert [i["id"] for i in page1["items"]] == [newest["id"]]
    sig0 = page1["sync_signature"]
    assert sig0

    store.update_murmur_text(old["id"], "oldest thought edited")
    sig1 = store.list_murmurs(limit=1, offset=0)["sync_signature"]
    assert sig1 != sig0

    store.delete_murmur(old["id"])
    sig2 = store.list_murmurs(limit=1, offset=0)["sync_signature"]
    assert sig2 != sig1
    assert sig2 != sig0
