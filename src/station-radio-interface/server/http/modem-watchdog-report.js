import fs from 'fs'
import path from 'path'

/**
 * Reads the cellular watchdog's state for the checkin (system/scripts/modem-watchdog.sh).
 *
 * The watchdog writes, in its state directory:
 *   status.json   current state (ok | failing | standby | disabled | skipped | ...),
 *                 ladder level, last action, reboot counts
 *   events.jsonl  one JSON object per line, each with an increasing `seq`
 *
 * The checkin carries status + every event the server has not yet received
 * (seq > acked); after a successful checkin the highest shipped seq is written to
 * `checkin-acked-seq`, so each event reaches the server once even when checkins fail
 * for days. Events are capped per checkin so the body stays well under the proxy's
 * 100 kB limit; older unshipped ones go out in the next checkin.
 *
 * Every method fails soft: a missing or corrupt file yields null / an empty list.
 * The checkin must never fail because of the watchdog (a thrown error there loses
 * the whole checkin).
 */
class ModemWatchdogReport {
  constructor(dir = '/var/lib/ctt-modem-watchdog', max_events = 25) {
    this.dir = dir
    this.max_events = max_events
  }

  get ack_file() { return path.join(this.dir, 'checkin-acked-seq') }

  ackedSeq() {
    try {
      const n = parseInt(fs.readFileSync(this.ack_file, 'utf8').trim(), 10)
      return Number.isFinite(n) ? n : 0
    } catch {
      return 0
    }
  }

  /** @returns {{status: object|null, events: object[], unsent: number}|null} */
  read() {
    try {
      if (!fs.existsSync(this.dir)) return null
      let status = null
      try {
        status = JSON.parse(fs.readFileSync(path.join(this.dir, 'status.json'), 'utf8'))
      } catch { /* not written yet */ }

      let acked = this.ackedSeq()
      // the watchdog's counter restarted (state wiped): resend from the beginning
      if (status && Number.isFinite(status.last_seq) && status.last_seq < acked) acked = 0

      let events = []
      try {
        events = fs.readFileSync(path.join(this.dir, 'events.jsonl'), 'utf8')
          .split('\n')
          .filter((line) => line.trim().length > 0)
          .map((line) => { try { return JSON.parse(line) } catch { return null } })
          .filter((e) => e && Number.isFinite(e.seq) && e.seq > acked)
      } catch { /* no events yet */ }

      if (!status && events.length === 0) return null
      const unsent = events.length
      return { status, events: events.slice(0, this.max_events), unsent }
    } catch {
      return null
    }
  }

  /** record that the server received every event up to and including `seq` */
  ack(seq) {
    if (!Number.isFinite(seq) || seq <= this.ackedSeq()) return
    try {
      const tmp = `${this.ack_file}.tmp`
      fs.writeFileSync(tmp, `${seq}\n`)
      fs.renameSync(tmp, this.ack_file)
    } catch (err) {
      console.error('modem watchdog: could not record acked seq', err.toString())
    }
  }
}

export { ModemWatchdogReport }
