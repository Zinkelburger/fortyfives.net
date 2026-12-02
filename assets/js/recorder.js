// rrweb's recorder, built on its own (priv/static/assets/recorder.js) so that
// only the game page downloads it: it is a quarter of app.js. The
// SessionRecorder hook loads this file when it first needs to record.
import {record} from "../vendor/rrweb-record"

window.rrwebRecord = record
