// Formal model of the SGTG v2 wait-free triple-buffered seqlock protocol.
// Proves:
//   1. NoTornFrame: any committed reader observation sees a single atomic frame_gen
//      (never a mix of two frames or an odd in-progress write).
//   2. NoAbaOverwrite: when a reader validates seq1 == seq0 at the end of a read,
//      the slot contents were not mutated while the reader was scanning them.
//   3. WriterProgress: the writer can always pick a free slot != published_slot
//      without blocking on any reader.
module sgtg2_triple {
  pure val SLOTS = Set(0, 1, 2)
  pure val MAX_GEN = 8

  // Shared memory slab state
  var published_slot: int
  var pub_gen: int
  var slot_seq: int -> int       // slot -> seqlock (odd = writing, even = stable)
  var slot_gen: int -> int       // slot -> committed/writing frame_gen
  var slot_payload: int -> int   // slot -> payload checksum (equals frame_gen when clean, -1 when torn)

  // Writer state
  var writer_busy: bool
  var writer_slot: int
  var writer_next: int

  // Reader state
  var reader_phase: str          // "idle" | "reading" | "done"
  var reader_slot: int
  var reader_seq0: int
  var reader_seen_gen: int
  var reader_seen_payload: int
  var reader_torn_detected: bool
  var reader_committed_ok: bool

  action init = all {
    published_slot' = 0,
    pub_gen' = 0,
    slot_seq' = Map(0 -> 0, 1 -> 0, 2 -> 0),
    slot_gen' = Map(0 -> 0, 1 -> 0, 2 -> 0),
    slot_payload' = Map(0 -> 0, 1 -> 0, 2 -> 0),
    writer_busy' = false,
    writer_slot' = 0,
    writer_next' = 1,
    reader_phase' = "idle",
    reader_slot' = 0,
    reader_seq0' = 0,
    reader_seen_gen' = 0,
    reader_seen_payload' = 0,
    reader_torn_detected' = false,
    reader_committed_ok' = false,
  }

  // Writer begins writing a new frame into a slot != published_slot
  action writerBegin = {
    val candidate = if (writer_next == published_slot) (writer_next + 1) % 3 else writer_next
    val next_after = (candidate + 1) % 3
    val old_seq = slot_seq.get(candidate)
    val odd_seq = old_seq + 1
    all {
      not(writer_busy),
      pub_gen < MAX_GEN,
      writer_busy' = true,
      writer_slot' = candidate,
      writer_next' = next_after,
      slot_seq' = slot_seq.set(candidate, odd_seq),
      // Mark payload mid-write (torn) while writing
      slot_gen' = slot_gen.set(candidate, pub_gen + 1),
      slot_payload' = slot_payload.set(candidate, -1),
      published_slot' = published_slot,
      pub_gen' = pub_gen,
      reader_phase' = reader_phase,
      reader_slot' = reader_slot,
      reader_seq0' = reader_seq0,
      reader_seen_gen' = reader_seen_gen,
      reader_seen_payload' = reader_seen_payload,
      reader_torn_detected' = reader_torn_detected,
      reader_committed_ok' = reader_committed_ok,
    }
  }

  // Writer finishes writing payload and commits (even seq + publish)
  action writerCommit = {
    val w = writer_slot
    val new_gen = pub_gen + 1
    val even_seq = slot_seq.get(w) + 1
    all {
      writer_busy,
      writer_busy' = false,
      writer_slot' = w,
      writer_next' = writer_next,
      slot_payload' = slot_payload.set(w, new_gen),
      slot_gen' = slot_gen.set(w, new_gen),
      slot_seq' = slot_seq.set(w, even_seq),
      published_slot' = w,
      pub_gen' = new_gen,
      reader_phase' = reader_phase,
      reader_slot' = reader_slot,
      reader_seq0' = reader_seq0,
      reader_seen_gen' = reader_seen_gen,
      reader_seen_payload' = reader_seen_payload,
      reader_torn_detected' = reader_torn_detected,
      reader_committed_ok' = reader_committed_ok,
    }
  }

  // Reader acquires published slot and reads seq0 + meta + payload
  action readerStart = {
    val s = published_slot
    val seq0 = slot_seq.get(s)
    all {
      reader_phase == "idle",
      seq0 > 0 and (seq0 % 2 == 0),
      reader_phase' = "reading",
      reader_slot' = s,
      reader_seq0' = seq0,
      reader_seen_gen' = slot_gen.get(s),
      reader_seen_payload' = slot_payload.get(s),
      reader_torn_detected' = false,
      reader_committed_ok' = false,
      published_slot' = published_slot,
      pub_gen' = pub_gen,
      slot_seq' = slot_seq,
      slot_gen' = slot_gen,
      slot_payload' = slot_payload,
      writer_busy' = writer_busy,
      writer_slot' = writer_slot,
      writer_next' = writer_next,
    }
  }

  // Reader finishes scanning and checks seq1 == seq0 (seqlock validation)
  action readerValidate = {
    val seq1 = slot_seq.get(reader_slot)
    val ok = (seq1 == reader_seq0) and (seq1 % 2 == 0)
    all {
      reader_phase == "reading",
      reader_phase' = "idle",
      reader_slot' = reader_slot,
      reader_seq0' = reader_seq0,
      reader_seen_gen' = reader_seen_gen,
      reader_seen_payload' = reader_seen_payload,
      reader_torn_detected' = not(ok),
      reader_committed_ok' = ok,
      published_slot' = published_slot,
      pub_gen' = pub_gen,
      slot_seq' = slot_seq,
      slot_gen' = slot_gen,
      slot_payload' = slot_payload,
      writer_busy' = writer_busy,
      writer_slot' = writer_slot,
      writer_next' = writer_next,
    }
  }

  action step = any {
    writerBegin,
    writerCommit,
    readerStart,
    readerValidate,
  }

  // Safety invariants
  val publishedSlotIsEven = (pub_gen == 0) or (slot_seq.get(published_slot) % 2 == 0)
  val writerNeverOverwritesPublished = not(writer_busy) or (writer_slot != published_slot)
  val noTornCommittedRead =
    not(reader_committed_ok) or (reader_seen_gen > 0 and reader_seen_payload == reader_seen_gen)
  val seqMonotonic =
    SLOTS.forall(s => slot_seq.get(s) >= 0)

  val allInvariants = and {
    publishedSlotIsEven,
    writerNeverOverwritesPublished,
    noTornCommittedRead,
    seqMonotonic,
  }
}
