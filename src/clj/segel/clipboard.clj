(ns segel.clipboard
  "In-process SQLite FTS5 clipboard history (replaces cliphist + clipboard-history watch).
  Backed by snabb's statically compiled SQLite 3.53 with FTS5."
  (:require [clojure.string :as str]
            [segel.core :as core]))

(def ^:private schema-sql
  "CREATE TABLE IF NOT EXISTS clipboard (
     id INTEGER PRIMARY KEY AUTOINCREMENT,
     ts INTEGER NOT NULL,
     content TEXT NOT NULL UNIQUE
   );
   CREATE VIRTUAL TABLE IF NOT EXISTS clipboard_fts USING fts5(
     content,
     content='clipboard',
     content_rowid='id'
   );
   CREATE TABLE IF NOT EXISTS keylog (
     id INTEGER PRIMARY KEY AUTOINCREMENT,
     ts INTEGER NOT NULL,
     kind TEXT NOT NULL,
     keys TEXT NOT NULL,
     effect TEXT NOT NULL
   );")

(defn init! [db-path]
  (when (core/db-open! db-path)
    (core/db-exec! schema-sql)))

(defn record!
  "Store a clipboard entry (deduplicated, newest first) and update FTS5 index."
  [text]
  (when (and (string? text) (not (str/blank? text)))
    (let [now (quot (System/currentTimeMillis) 1000)]
      (core/db-exec! "DELETE FROM clipboard WHERE content = ?" [text])
      (core/db-exec! "INSERT INTO clipboard (ts, content) VALUES (?, ?)" [now text])
      (core/db-exec! "INSERT INTO clipboard_fts(clipboard_fts) VALUES('rebuild')")
      ;; Cap history at 500 entries.
      (core/db-exec! "DELETE FROM clipboard WHERE id NOT IN (SELECT id FROM clipboard ORDER BY id DESC LIMIT 500)"))))

(defn search
  "Full-text search clipboard history using SQLite FTS5, or latest 50 when query is blank."
  [query]
  (let [rows (if (str/blank? query)
               (core/db-query "SELECT id, content FROM clipboard ORDER BY id DESC LIMIT 50")
               (let [q (str "\"" (str/replace query "\"" "\"\"") "\"*")]
                 (or (seq (core/db-query
                           "SELECT c.id, c.content FROM clipboard_fts f JOIN clipboard c ON c.id = f.rowid WHERE clipboard_fts MATCH ? ORDER BY c.id DESC LIMIT 50"
                           [q]))
                     (core/db-query
                      "SELECT id, content FROM clipboard WHERE content LIKE ? ORDER BY id DESC LIMIT 50"
                      [(str "%" query "%")]))))]
    (mapv (fn [[id content]]
            {:id id
             :label (-> (str/replace content #"\s+" " ")
                        (as-> s (if (> (count s) 96) (str (subs s 0 93) "...") s)))
             :value content
             :source "clip"})
          rows)))

(defn log-key!
  "Zero-fork in-process keylog insert (replaces spawning ~/.local/bin/keylog on every chord)."
  [kind keys-str effect]
  (let [now (quot (System/currentTimeMillis) 1000)]
    (core/db-exec! "INSERT INTO keylog (ts, kind, keys, effect) VALUES (?, ?, ?, ?)"
                   [now (name kind) (or keys-str "") (or effect "")])))
