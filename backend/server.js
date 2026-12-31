
const express = require('express');
const http = require('http');
const path = require('path');
const fs = require('fs');
const crypto = require('crypto');
const { Server } = require('socket.io');
const multer = require('multer');

const app = express();
const server = http.createServer(app);

const io = new Server(server, {
  cors: { origin: '*' },
});

const PORT = Number(process.env.PORT) || 3000;
const UPLOAD_DIR = process.env.UPLOAD_DIR
  ? path.resolve(process.env.UPLOAD_DIR)
  : path.join(__dirname, 'uploads');

fs.mkdirSync(UPLOAD_DIR, { recursive: true });

app.use(express.json({ limit: '100kb' }));

// Serve uploaded recordings so they can be played/downloaded directly in a
// browser, e.g. https://<host>/uploads/<filename>.
// NOTE: on Render's free tier this is EPHEMERAL disk — files are wiped on
// restart/redeploy. Firebase Storage (next step) is required for durability.
app.use('/uploads', express.static(UPLOAD_DIR));

// ------------------------------------------------------------
// IN-MEMORY INCIDENT STORE (NO DATABASE IN THIS STEP)
// ------------------------------------------------------------

const incidents = new Map();

function normalizeLocation(location, fallbackTimestamp) {
  if (
    !location ||
    typeof location !== 'object' ||
    typeof location.lat !== 'number' ||
    typeof location.lng !== 'number'
  ) {
    return null;
  }

  return {
    lat: location.lat,
    lng: location.lng,
    accuracy: typeof location.accuracy === 'number' ? location.accuracy : null,
    timestamp: fallbackTimestamp,
  };
}

function recordLocationUpdate({ incidentId, alertId, location, timestamp }) {
  const id =
    typeof incidentId === 'string' && incidentId.trim().length > 0
      ? incidentId.trim()
      : null;

  const ts =
    typeof timestamp === 'string' && timestamp.trim().length > 0
      ? timestamp
      : new Date().toISOString();

  const point = normalizeLocation(location, ts);
  if (!id || !point) {
    return null;
  }

  const existing = incidents.get(id);
  if (existing) {
    if (existing.alertId == null && alertId != null) {
      existing.alertId = alertId;
    }
    existing.lastLocation = point;
    existing.lastUpdatedAt = ts;
    existing.locationHistory.push(point);
    return existing;
  }

  const minimalIncident = {
    incidentId: id,
    alertId: alertId ?? null,
    triggerType: null,
    location: point,
    timestamp: ts,
    status: 'active',
    locationHistory: [point],
    lastLocation: point,
    lastUpdatedAt: ts,
    acknowledged: false,
    acknowledgedAt: null,
    acknowledgedBy: null,
  };

  incidents.set(id, minimalIncident);
  return minimalIncident;
}

function escapeHtml(value) {
  return String(value)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

// ------------------------------------------------------------
// AUDIO VALIDATION
// ------------------------------------------------------------

const allowedAudioTypes = new Set([
  'audio/mp4',
  'audio/m4a',
  'audio/x-m4a',
  'audio/mpeg',
  'audio/aac',
  'audio/wav',
  'audio/x-wav',
  'audio/ogg',
  'audio/webm',
  'audio/3gpp',
  'application/octet-stream',
]);

const allowedExtensions = new Set([
  '.m4a',
  '.mp4',
  '.mp3',
  '.aac',
  '.wav',
  '.ogg',
  '.webm',
  '.3gp',
]);

const storage = multer.diskStorage({
  destination: (req, file, cb) => {
    cb(null, UPLOAD_DIR);
  },

  filename: (req, file, cb) => {
    const ext = path.extname(file.originalname).toLowerCase();
    const uniqueName = `${crypto.randomUUID()}${ext}`;

    cb(null, uniqueName);
  },
});

const upload = multer({
  storage,
  limits: {
    fileSize: 10 * 1024 * 1024,
    files: 1,
    fields: 10,
  },

  fileFilter: (req, file, cb) => {
    const ext = path.extname(file.originalname).toLowerCase();
    const mime = file.mimetype.toLowerCase();

    if (
      allowedExtensions.has(ext) &&
      allowedAudioTypes.has(mime)
    ) {
      return cb(null, true);
    }

    cb(new Error(
      `Unsupported audio format: ${file.mimetype}, ${ext || 'no extension'}`
    ));
  },
});

// ------------------------------------------------------------
// HEALTH CHECK
// ------------------------------------------------------------

app.get('/', (req, res) => {
  res.send('Whisper Shield Backend Running');
});

app.get('/health', (req, res) => {
  res.status(200).json({
    status: 'OK',
    service: 'whisper-shield-backend',
    uptimeSeconds: Math.floor(process.uptime()),
    timestamp: new Date().toISOString(),
  });
});

// ------------------------------------------------------------
// SOS ALERT
// ------------------------------------------------------------

app.post('/api/trigger', (req, res) => {
  const body = req.body;

  if (
    !body ||
    typeof body !== 'object' ||
    Array.isArray(body)
  ) {
    return res.status(400).json({
      status: 'ERROR',
      message: 'Invalid SOS data.',
    });
  }

  const alertId = Date.now();
  const incidentId =
    typeof body.incidentId === 'string' && body.incidentId.trim().length > 0
      ? body.incidentId.trim()
      : null;
  const triggerTimestamp =
    typeof body.timestamp === 'string' && body.timestamp.trim().length > 0
      ? body.timestamp
      : new Date().toISOString();

  // Optional user name (from the app's contacts screen). Empty when not saved.
  const rawName = typeof body.name === 'string' ? body.name.trim() : '';
  const incidentName = rawName.length > 0 ? rawName.slice(0, 60) : null;

  const alert = {
    ...body,
    alertId,
    ...(incidentId ? { incidentId } : {}),
  };

  if (incidentId) {
    const initialPoint = normalizeLocation(alert.location, triggerTimestamp);
    incidents.set(incidentId, {
      incidentId,
      alertId,
      name: incidentName,
      triggerType: alert.triggerType ?? null,
      location: initialPoint ?? (alert.location ?? null),
      timestamp: triggerTimestamp,
      status: 'active',
      locationHistory: initialPoint ? [initialPoint] : [],
      lastLocation: initialPoint ?? (alert.location ?? null),
      lastUpdatedAt: triggerTimestamp,
      // Acknowledgement ("I am coming" button on the tracking page).
      acknowledged: false,
      acknowledgedAt: null,
      acknowledgedBy: null,
    });
  }

  console.log('SOS TRIGGER RECEIVED', {
    alertId,
    incidentId,
    triggerType: alert.triggerType,
    location: alert.location ?? null,
    timestamp: alert.timestamp,
  });

  io.emit('sos-alert', alert);

  return res.status(200).json({
    status: 'OK',
    message: 'SOS alert broadcast.',
    alertId,
    incidentId,
  });
});

// ------------------------------------------------------------
// GET INCIDENT JSON & LIVE TRACKING HTML PAGE
// ------------------------------------------------------------

app.get('/api/incident/:incidentId', (req, res) => {
  const incidentId = req.params.incidentId;
  const incident = incidents.get(incidentId);

  if (!incident) {
    return res.status(404).json({
      status: 'ERROR',
      message: 'Incident not found.',
    });
  }

  return res.status(200).json(ensureAckFields(incident));
});

// ------------------------------------------------------------
// SOS ACKNOWLEDGEMENT ("✓ Main aa raha hoon / I am coming")
//   POST /api/incidents/:incidentId/acknowledge -> record (works only once)
//   GET  /api/incidents/:incidentId/acknowledge -> current status (app polls)
// ------------------------------------------------------------

function ensureAckFields(incident) {
  if (incident.acknowledged === undefined) incident.acknowledged = false;
  if (incident.acknowledgedAt === undefined) incident.acknowledgedAt = null;
  if (incident.acknowledgedBy === undefined) incident.acknowledgedBy = null;
  return incident;
}

app.post('/api/incidents/:incidentId/acknowledge', (req, res) => {
  const incidentId = req.params.incidentId;
  const incident = incidents.get(incidentId);

  if (!incident) {
    return res.status(404).json({
      status: 'ERROR',
      message: 'Incident not found.',
      incidentId,
    });
  }

  ensureAckFields(incident);

  // The button works ONLY once: a repeat tap is a no-op that simply reports the
  // original acknowledgement (keeps the first timestamp).
  if (incident.acknowledged) {
    return res.status(200).json({
      status: 'OK',
      incidentId,
      acknowledged: true,
      acknowledgedAt: incident.acknowledgedAt,
      acknowledgedBy: incident.acknowledgedBy,
      alreadyAcknowledged: true,
    });
  }

  const rawName =
    req.body && typeof req.body.name === 'string' ? req.body.name.trim() : '';
  const acknowledgedBy = rawName.length > 0 ? rawName.slice(0, 60) : null;

  incident.acknowledged = true;
  incident.acknowledgedAt = new Date().toISOString();
  incident.acknowledgedBy = acknowledgedBy;

  console.log('SOS ACKNOWLEDGED', {
    incidentId,
    acknowledgedAt: incident.acknowledgedAt,
    acknowledgedBy,
  });

  // Tell the app immediately so it can stop the reminder SMS loop.
  io.emit('sos-acknowledged', {
    incidentId,
    acknowledgedAt: incident.acknowledgedAt,
    acknowledgedBy,
  });

  return res.status(200).json({
    status: 'OK',
    incidentId,
    acknowledged: true,
    acknowledgedAt: incident.acknowledgedAt,
    acknowledgedBy,
    alreadyAcknowledged: false,
  });
});

app.get('/api/incidents/:incidentId/acknowledge', (req, res) => {
  const incidentId = req.params.incidentId;
  const incident = incidents.get(incidentId);

  if (!incident) {
    return res.status(404).json({
      status: 'ERROR',
      message: 'Incident not found.',
      incidentId,
    });
  }

  ensureAckFields(incident);

  return res.status(200).json({
    incidentId,
    acknowledged: incident.acknowledged === true,
    acknowledgedAt: incident.acknowledgedAt,
    acknowledgedBy: incident.acknowledgedBy,
  });
});

app.get('/track/:incidentId', (req, res) => {
  const incidentId = req.params.incidentId;
  const safeId = escapeHtml(incidentId);
  const encodedId = JSON.stringify(encodeURIComponent(incidentId));

  const html = `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  <title>Whisper Shield Live Tracking - ${safeId}</title>
  <style>
    * { box-sizing: border-box; }
    body { font-family: system-ui, -apple-system, sans-serif; margin: 0; padding: 16px 16px 130px; background: #eef0f3; color: #1f2937; }
    .wrap { max-width: 480px; margin: 0 auto; }
    .banner { background: #dc2626; color: #fff; border-radius: 16px; padding: 18px 16px; box-shadow: 0 8px 20px rgba(220,38,38,0.30); }
    .banner h1 { margin: 0; font-size: 20px; line-height: 1.35; }
    .banner .time { margin-top: 8px; font-size: 14px; opacity: 0.95; }
    .card { background: #fff; border-radius: 16px; padding: 16px; margin-top: 14px; box-shadow: 0 4px 14px rgba(15,23,42,0.08); }
    .card h2 { margin: 0 0 10px; font-size: 15px; font-weight: 700; color: #374151; }
    #mapWrap { position: relative; }
    #map { height: 58vh; min-height: 280px; max-height: 460px; width: 100%; border-radius: 12px; background: #e5e7eb; }
    .follow { position: absolute; right: 10px; bottom: 10px; z-index: 1000; padding: 8px 12px; border: 2px solid #dc2626; border-radius: 999px; background: #fff; color: #dc2626; font-size: 13px; font-weight: 700; cursor: pointer; box-shadow: 0 2px 8px rgba(0,0,0,0.25); }
    .follow.on { background: #16a34a; color: #fff; border-color: #16a34a; }
    .mapsbtn { display: block; width: 100%; margin-top: 14px; padding: 16px 12px; border-radius: 14px; background: #2563eb; color: #fff; font-size: 17px; font-weight: 800; text-align: center; text-decoration: none; box-shadow: 0 6px 18px rgba(37,99,235,0.30); }
    .status { font-size: 17px; font-weight: 700; }
    .status .sub { display: block; font-size: 13px; font-weight: 500; color: #6b7280; margin-top: 4px; }
    .timeline { list-style: none; margin: 0; padding: 0; }
    .timeline li { position: relative; margin-left: 6px; padding: 0 0 16px 22px; border-left: 2px solid #e5e7eb; }
    .timeline li:last-child { padding-bottom: 0; border-left-color: transparent; }
    .timeline li::before { content: ''; position: absolute; left: -7px; top: 2px; width: 12px; height: 12px; border-radius: 50%; background: #9ca3af; box-shadow: 0 0 0 3px #fff; }
    .timeline li.done::before { background: #16a34a; }
    .timeline .t { font-size: 14px; font-weight: 600; }
    .timeline .s { font-size: 12px; color: #6b7280; margin-top: 2px; }
    .small { font-size: 12px; color: #6b7280; word-break: break-all; }
    .small a { color: #2563eb; }
    .map-off { display: none; }
    .audio { width: 100%; }
    .ackbar { position: fixed; left: 0; right: 0; bottom: 0; padding: 12px 16px calc(12px + env(safe-area-inset-bottom, 0px)); background: rgba(238,240,243,0.96); backdrop-filter: blur(6px); }
    .ackbar .inner { max-width: 480px; margin: 0 auto; }
    button.ack { display: block; width: 100%; padding: 18px 12px; border: 0; border-radius: 14px; background: #dc2626; color: #fff; font-size: 18px; font-weight: 800; cursor: pointer; box-shadow: 0 6px 18px rgba(220,38,38,0.30); }
    button.ack:disabled { background: #9ca3af; box-shadow: none; cursor: default; }
    .ack-done { margin-top: 14px; padding: 14px; border-radius: 12px; background: #ecfdf5; border: 1px solid #16a34a; color: #065f46; font-weight: 700; text-align: center; font-size: 14px; }
    .ack-done.hidden { display: none; }
  </style>
  <link rel="stylesheet" href="https://unpkg.com/leaflet@1.9.4/dist/leaflet.css" />
</head>
<body>
  <div class="wrap">
    <div class="banner">
      <h1 id="bannerTitle">&#128680; Someone khatre me hai / Someone is in danger</h1>
      <div class="time" id="bannerTime">SOS samay load ho raha hai... / Loading SOS time...</div>
    </div>

    <div class="card" id="mapCard">
      <div id="mapWrap">
        <div id="map"></div>
        <button id="followBtn" class="follow on">&#9989; Follow ho raha hai / Following</button>
      </div>
    </div>

    <a id="mapsLink" class="mapsbtn" href="#" target="_blank" rel="noopener noreferrer">&#129517; Google Maps me kholo / Open in Google Maps</a>

    <div class="card">
      <h2>Status / Sthiti</h2>
      <div class="status">
        <span id="statusLine">&#9203; Madad ka intezaar hai / Waiting for help</span>
        <span class="sub" id="statusSub"></span>
      </div>
    </div>

    <div class="card">
      <h2>Timeline</h2>
      <ul class="timeline">
        <li class="done">
          <div class="t">&#128680; SOS bheja gaya / SOS triggered</div>
          <div class="s" id="tlSosTime">-</div>
        </li>
        <li>
          <div class="t">&#128205; Live location</div>
          <div class="s" id="tlLoc">GPS ka intezaar... / Waiting for GPS...</div>
        </li>
        <li id="tlAckLi" style="display: none">
          <div class="t">&#9989; Madad confirm hui / Help confirmed</div>
          <div class="s" id="tlAckTime">-</div>
        </li>
      </ul>
    </div>

    <div class="card" id="audioCard" style="display: none">
      <h2>&#127908; Recording suno / Listen to recording</h2>
      <audio id="audioPlayer" class="audio" controls preload="none"></audio>
    </div>

    <div class="card">
      <div class="small" id="coords">Lat/Lng: -</div>
      <div class="small" id="note">Auto-refresh every 10 seconds.</div>
    </div>
  </div>

  <div class="ackbar">
    <div class="inner">
      <button id="ackBtn" class="ack">&#10003; Main aa raha hoon / I am coming</button>
      <div id="ackDone" class="ack-done hidden">
        Dhanyavaad. Ab reminder band ho gaya. / Thank you. Reminders stopped.
      </div>
    </div>
  </div>
  <script src="https://unpkg.com/leaflet@1.9.4/dist/leaflet.js"></script>
  <script src="/socket.io/socket.io.js"></script>
  <script>
    const encodedIncidentId = ${encodedId};
    const incidentId = decodeURIComponent(encodedIncidentId);
    const apiUrl = '/api/incident/' + encodedIncidentId;

    const ackBtn = document.getElementById('ackBtn');
    const ackDone = document.getElementById('ackDone');

    // ---------- Small display helpers (only real incident data) ----------
    function fmtTime(value) {
      if (!value) return '';
      const d = new Date(value);
      return isNaN(d.getTime()) ? '' : d.toLocaleString();
    }

    // Banner: real name when the incident has one, otherwise a generic phrase.
    // SOS time from the incident timestamp.
    function applyBanner(data) {
      const title = document.getElementById('bannerTitle');
      const name = data && typeof data.name === 'string' ? data.name.trim() : '';
      title.textContent = name
        ? '\uD83D\uDEA8 ' + name + ' khatre me hai / ' + name + ' is in danger'
        : '\uD83D\uDEA8 Someone khatre me hai / Someone is in danger';
      const el = document.getElementById('bannerTime');
      const t = fmtTime(data && data.timestamp);
      el.textContent = t
        ? 'SOS: ' + t
        : 'SOS samay uplabdh nahi / SOS time unavailable';
    }

    // Status card: waiting for help vs someone is coming.
    function applyStatusCard(data) {
      if (!data) return;
      const line = document.getElementById('statusLine');
      const sub = document.getElementById('statusSub');
      if (data.acknowledged) {
        line.textContent = '\u2705 Koi aa raha hai / Someone is coming';
        const t = fmtTime(data.acknowledgedAt);
        sub.textContent = t ? 'Madad confirm: ' + t : '';
      } else {
        line.textContent = '\u23F3 Madad ka intezaar hai / Waiting for help';
        sub.textContent = '';
      }
    }

    // Timeline: SOS time, and the acknowledgement event (only when it happened).
    function applyTimeline(data) {
      if (!data) return;
      const sos = fmtTime(data.timestamp);
      if (sos) document.getElementById('tlSosTime').textContent = sos;
      if (data.acknowledged) {
        document.getElementById('tlAckTime').textContent =
          fmtTime(data.acknowledgedAt) || '-';
        document.getElementById('tlAckLi').style.display = '';
      }
    }

    // Audio card: shown ONLY when this incident already has a recording.
    function applyAudio(data) {
      const card = document.getElementById('audioCard');
      const player = document.getElementById('audioPlayer');
      let url = '';
      if (data && data.audioUrl) {
        url = data.audioUrl;
      } else if (data && data.audioFilename) {
        url = '/uploads/' + data.audioFilename;
      }
      if (url) {
        if (player.getAttribute('src') !== url) player.setAttribute('src', url);
        card.style.display = '';
      } else {
        card.style.display = 'none';
      }
    }

    // Shows the "thank you" state and hides/disables the button. Safe to call
    // repeatedly (e.g. from the 10s refresh or a socket event).
    function applyAck(data) {
      ackBtn.style.display = 'none';
      ackBtn.disabled = true;
      ackDone.classList.remove('hidden');
      if (data && data.acknowledgedAt) {
        ackDone.textContent =
          'Dhanyavaad. Ab reminder band ho gaya. / Thank you. Reminders stopped. (' +
          new Date(data.acknowledgedAt).toLocaleString() + ')';
      }
    }

    // The button works only ONCE. The backend also ignores repeat taps.
    ackBtn.addEventListener('click', async () => {
      ackBtn.disabled = true;
      const note = document.getElementById('note');
      try {
        const res = await fetch(
          '/api/incidents/' + encodedIncidentId + '/acknowledge',
          {
            method: 'POST',
            headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({}),
          }
        );
        const data = await res.json().catch(() => ({}));
        if (res.ok) {
          applyAck(data);
          applyStatusCard({ acknowledged: true, acknowledgedAt: data.acknowledgedAt });
          applyTimeline({ acknowledged: true, acknowledgedAt: data.acknowledgedAt });
        } else {
          ackBtn.disabled = false;
          note.textContent =
            'Could not record acknowledgement (HTTP ' + res.status + '). Please try again.';
        }
      } catch (err) {
        ackBtn.disabled = false;
        note.textContent = 'Network error. Please try again.';
      }
    });

    function applyLocation(loc, lastUpdatedAt) {
      const coords = document.getElementById('coords');
      const link = document.getElementById('mapsLink');
      if (loc && typeof loc.lat === 'number' && typeof loc.lng === 'number') {
        coords.textContent =
          'Lat ' + loc.lat.toFixed(6) + ' , Lng ' + loc.lng.toFixed(6);
        link.href =
          'https://www.google.com/maps/search/?api=1&query=' + loc.lat + ',' + loc.lng;
        link.style.display = '';
      } else {
        coords.textContent = 'Location abhi nahi / Location not yet';
        link.href = '#';
        link.style.display = 'none';
      }
      const upd = fmtTime(lastUpdatedAt);
      if (upd) {
        document.getElementById('tlLoc').textContent = 'Last update: ' + upd;
      }
    }

    // ---------- Smooth live map (WhatsApp-style marker animation) ----------
    const ANIM_MS = 9000;   // each hop animates over 9 seconds
    let map = null;
    let marker = null;
    let accCircle = null;
    let trailLine = null;
    let mapReady = false;
    let follow = true;      // auto-follow until the user drags the map
    let currentPos = null;  // { lat, lng } currently drawn (animated) position
    let lastTarget = null;  // last requested target (dedupe repeats)
    let animRaf = null;     // active requestAnimationFrame handle
    let lastTrailAt = 0;
    let seeded = false;

    function easeInOut(t) {
      return t < 0.5 ? 2 * t * t : 1 - Math.pow(-2 * t + 2, 2) / 2;
    }

    function setFollowButton() {
      const b = document.getElementById('followBtn');
      if (!b) return;
      b.textContent = follow
        ? '\u2705 Follow ho raha hai / Following'
        : '\uD83D\uDCCD Follow karo / Follow';
      b.className = follow ? 'follow on' : 'follow';
    }

    function initMap() {
      if (typeof L === 'undefined') {
        // CDN blocked -> hide just the map card; banner, status, timeline and
        // the acknowledgement button still work.
        const card = document.getElementById('mapCard');
        if (card) card.style.display = 'none';
        return;
      }
      map = L.map('map', { zoomControl: true });
      L.tileLayer('https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png', {
        maxZoom: 19,
        attribution: '&copy; OpenStreetMap contributors',
      }).addTo(map);
      map.setView([20.5937, 78.9629], 4);    // India, until the first fix
      trailLine = L.polyline([], {
        color: '#7c4dff', weight: 3, opacity: 0.55,
      }).addTo(map);
      map.on('dragstart', () => { follow = false; setFollowButton(); });
      mapReady = true;
      setFollowButton();
    }

    document.getElementById('followBtn').addEventListener('click', () => {
      follow = true;
      setFollowButton();
      if (mapReady && currentPos) {
        map.setView(
          [currentPos.lat, currentPos.lng],
          Math.max(map.getZoom(), 16)
        );
      }
    });

    function drawMarkerAt(lat, lng, accuracy) {
      if (!mapReady) return;
      const ll = [lat, lng];
      if (!marker) {
        marker = L.circleMarker(ll, {
          radius: 7, color: '#ffffff', weight: 3,
          fillColor: '#dc2626', fillOpacity: 1,
        }).addTo(map);
      } else {
        marker.setLatLng(ll);
      }
      // Accuracy circle (when reported) moves with the marker.
      if (typeof accuracy === 'number' && accuracy > 0) {
        if (!accCircle) {
          accCircle = L.circle(ll, {
            radius: accuracy, color: '#dc2626', weight: 1,
            fillColor: '#dc2626', fillOpacity: 0.12,
          }).addTo(map);
        } else {
          accCircle.setLatLng(ll);
          accCircle.setRadius(accuracy);
        }
      }
    }

    function pushTrail(lat, lng, force) {
      if (!mapReady || !trailLine) return;
      const now = performance.now();
      if (!force && now - lastTrailAt < 300) return;  // throttle trail points
      lastTrailAt = now;
      trailLine.addLatLng([lat, lng]);
    }

    function stopAnim() {
      if (animRaf) { cancelAnimationFrame(animRaf); animRaf = null; }
    }

    function animateTo(lat, lng, accuracy) {
      if (!mapReady) return;

      // First fix: place the marker directly, no animation.
      if (!currentPos) {
        currentPos = { lat, lng };
        lastTarget = { lat, lng };
        seeded = true;
        drawMarkerAt(lat, lng, accuracy);
        pushTrail(lat, lng, true);
        map.setView([lat, lng], 16);
        return;
      }

      // Start from the CURRENT animated position, so a tick arriving
      // mid-animation continues smoothly from where the marker is now.
      const from = { lat: currentPos.lat, lng: currentPos.lng };
      const to = { lat, lng };
      lastTarget = to;
      stopAnim();
      const start = performance.now();

      function step(now) {
        const t = Math.min(1, (now - start) / ANIM_MS);
        const e = easeInOut(t);
        const lat2 = from.lat + (to.lat - from.lat) * e;
        const lng2 = from.lng + (to.lng - from.lng) * e;
        currentPos = { lat: lat2, lng: lng2 };
        drawMarkerAt(lat2, lng2, accuracy);
        pushTrail(lat2, lng2, false);
        if (follow) map.panTo([lat2, lng2], { animate: false });
        if (t < 1) {
          animRaf = requestAnimationFrame(step);
        } else {
          animRaf = null;
          pushTrail(to.lat, to.lng, true);
        }
      }
      animRaf = requestAnimationFrame(step);
    }

    function handleLocation(loc, accuracyOverride) {
      if (!mapReady || !loc) return;
      if (typeof loc.lat !== 'number' || typeof loc.lng !== 'number') return;
      // Dedupe so the 10s polling never re-animates an unchanged position.
      if (lastTarget &&
          Math.abs(lastTarget.lat - loc.lat) < 1e-7 &&
          Math.abs(lastTarget.lng - loc.lng) < 1e-7) {
        return;
      }
      const accuracy = typeof accuracyOverride === 'number'
        ? accuracyOverride
        : (typeof loc.accuracy === 'number' ? loc.accuracy : null);
      animateTo(loc.lat, loc.lng, accuracy);
    }

    // Seed marker + trail from stored history (no animation) so a fresh page
    // load immediately shows the path travelled so far.
    function seedFromHistory(history) {
      if (seeded || !mapReady || !Array.isArray(history) || history.length === 0) {
        return;
      }
      const pts = history
        .filter((p) => p && typeof p.lat === 'number' && typeof p.lng === 'number')
        .map((p) => [p.lat, p.lng]);
      if (pts.length === 0) return;
      seeded = true;
      trailLine.setLatLngs(pts);
      const last = history[history.length - 1];
      const acc = typeof last.accuracy === 'number' ? last.accuracy : null;
      currentPos = { lat: last.lat, lng: last.lng };
      lastTarget = { lat: last.lat, lng: last.lng };
      drawMarkerAt(last.lat, last.lng, acc);
      map.setView([last.lat, last.lng], 16);
    }

    initMap();

    async function refresh() {
      const note = document.getElementById('note');
      try {
        const res = await fetch(apiUrl, { cache: 'no-store' });
        if (res.status === 404) {
          note.textContent =
            'Incident abhi nahi mila. Har 10 second retry. / Incident not found yet. Retrying every 10s.';
          return;
        }
        if (!res.ok) {
          note.textContent = 'Error (HTTP ' + res.status + '). Retrying...';
          return;
        }
        const data = await res.json();
        applyBanner(data);
        applyStatusCard(data);
        applyTimeline(data);
        applyAudio(data);
        applyLocation(data.lastLocation || data.location, data.lastUpdatedAt);
        // Map: seed from history (no animation) the first time, then keep the
        // marker animated as new positions arrive.
        seedFromHistory(data.locationHistory);
        handleLocation(data.lastLocation || data.location);
        // Reflect an acknowledgement that happened earlier (or on another phone).
        if (data.acknowledged) {
          applyAck({ acknowledgedAt: data.acknowledgedAt });
        }
        note.textContent =
          'Last checked: ' + new Date().toLocaleTimeString() + ' (auto-refresh every 10s)';
      } catch (err) {
        note.textContent = 'Network error. Retrying in 10 seconds...';
      }
    }

    refresh();
    setInterval(refresh, 10000);

    // Phase 2: live location updates over Socket.IO (no page refresh needed).
    try {
      const socket = io();
      socket.on('sos-location-update', (data) => {
        if (!data || data.incidentId !== incidentId || !data.location) return;
        applyLocation(data.location, data.timestamp);
        handleLocation(data.location);
        document.getElementById('note').textContent =
          'Live update ' + new Date().toLocaleTimeString();
      });
      socket.on('sos-acknowledged', (data) => {
        if (!data || data.incidentId !== incidentId) return;
        applyAck(data);
        applyStatusCard({ acknowledged: true, acknowledgedAt: data.acknowledgedAt });
        applyTimeline({ acknowledged: true, acknowledgedAt: data.acknowledgedAt });
      });
    } catch (err) {
      // Socket.IO unavailable — the 10s polling above still keeps it fresh.
    }
  </script>
</body>
</html>`;

  res.setHeader('Content-Type', 'text/html; charset=utf-8');
  return res.status(200).send(html);
});

// ------------------------------------------------------------
// LIVE LOCATION UPDATES (EVERY 30 SECONDS DURING ACTIVE SOS)
// ------------------------------------------------------------

app.post('/api/location-update', (req, res) => {
  const body = req.body;

  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    return res.status(400).json({
      status: 'ERROR',
      message: 'Invalid location update payload.',
    });
  }

  const incidentId =
    typeof body.incidentId === 'string' && body.incidentId.trim().length > 0
      ? body.incidentId.trim()
      : null;

  const location = body.location;

  if (
    !incidentId ||
    !location ||
    typeof location !== 'object' ||
    typeof location.lat !== 'number' ||
    typeof location.lng !== 'number'
  ) {
    return res.status(400).json({
      status: 'ERROR',
      message: 'incidentId and valid numeric location { lat, lng } are required.',
    });
  }

  const update = {
    incidentId,
    alertId: body.alertId ?? null,
    location: {
      lat: location.lat,
      lng: location.lng,
      accuracy: typeof location.accuracy === 'number' ? location.accuracy : null,
    },
    timestamp:
      typeof body.timestamp === 'string' && body.timestamp.trim().length > 0
        ? body.timestamp
        : new Date().toISOString(),
  };

  console.log('SOS LOCATION UPDATE RECEIVED', update);

  recordLocationUpdate(update);

  io.emit('sos-location-update', update);

  return res.status(200).json({
    status: 'OK',
    message: 'Live location update received.',
    incidentId: update.incidentId,
  });
});

// ------------------------------------------------------------
// PHASE 2: LIVE LOCATION (REST)
//   POST /api/location/update          -> store + broadcast a GPS tick
//   GET  /api/incidents/:id/location   -> latest location for an incident
// ------------------------------------------------------------

app.post('/api/location/update', (req, res) => {
  const body = req.body;

  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    return res.status(400).json({
      status: 'ERROR',
      message: 'Invalid location update payload.',
    });
  }

  const incidentId =
    typeof body.incidentId === 'string' && body.incidentId.trim().length > 0
      ? body.incidentId.trim()
      : null;

  // Accept a flat { lat, lng } body, or a nested { location: { lat, lng } }.
  const source =
    body.location && typeof body.location === 'object' ? body.location : body;

  const lat = Number(source.lat);
  const lng = Number(source.lng);

  if (!incidentId || !Number.isFinite(lat) || !Number.isFinite(lng)) {
    return res.status(400).json({
      status: 'ERROR',
      message: 'incidentId and numeric lat/lng are required.',
    });
  }

  const accuracy =
    typeof source.accuracy === 'number' && Number.isFinite(source.accuracy)
      ? source.accuracy
      : null;

  const timestamp =
    typeof body.timestamp === 'string' && body.timestamp.trim().length > 0
      ? body.timestamp
      : new Date().toISOString();

  const update = {
    incidentId,
    alertId: body.alertId ?? null,
    location: { lat, lng, accuracy },
    timestamp,
  };

  console.log('LIVE LOCATION UPDATE (REST) RECEIVED', update);

  // Store latest location and append to the incident record.
  recordLocationUpdate(update);

  // Broadcast to /track/:incidentId viewers over the existing Socket.IO server.
  io.emit('sos-location-update', update);

  return res.status(200).json({
    status: 'OK',
    message: 'Live location update stored.',
    incidentId,
    location: update.location,
    timestamp,
  });
});

app.get('/api/incidents/:incidentId/location', (req, res) => {
  const incidentId = req.params.incidentId;
  const incident = incidents.get(incidentId);

  if (!incident) {
    return res.status(404).json({
      status: 'ERROR',
      message: 'Incident not found.',
    });
  }

  return res.status(200).json({
    incidentId,
    status: incident.status,
    location: incident.lastLocation ?? incident.location ?? null,
    lastUpdatedAt: incident.lastUpdatedAt ?? incident.timestamp ?? null,
  });
});

// ------------------------------------------------------------
// AUDIO UPLOAD
// ------------------------------------------------------------

app.post('/api/upload-audio', (req, res, next) => {
  // This message appears as soon as the upload route is reached.
  console.log('\nAUDIO UPLOAD REQUEST RECEIVED');

  console.log('Request content type:', req.headers['content-type']);

  upload.single('audio')(req, res, (err) => {
    if (err) {
      console.error('AUDIO UPLOAD ERROR:', err.message);
      return next(err);
    }

    if (!req.file) {
      console.error('AUDIO UPLOAD FAILED: No file received.');

      return res.status(400).json({
        status: 'ERROR',
        message: 'No audio file received.',
      });
    }

    const alertId = req.body.alertId;

    if (
      typeof alertId !== 'string' ||
      alertId.trim().length === 0 ||
      alertId.length > 128
    ) {
      console.error(
        'AUDIO UPLOAD FAILED: Missing or invalid alertId.',
        { receivedAlertId: alertId }
      );

      fs.unlink(req.file.path, (unlinkError) => {
        if (unlinkError) {
          console.error(
            'Could not remove invalid upload:',
            unlinkError.message
          );
        }
      });

      return res.status(400).json({
        status: 'ERROR',
        message: 'Missing or invalid alertId.',
      });
    }

    const incidentId =
      typeof req.body.incidentId === 'string' &&
      req.body.incidentId.trim().length > 0
        ? req.body.incidentId.trim()
        : null;

    const audioUrl = `/uploads/${req.file.filename}`;

    // Attach the recording to the matching incident so it can be looked up
    // later via GET /api/incidents/:incidentId/audio.
    if (incidentId && incidents.has(incidentId)) {
      const incident = incidents.get(incidentId);
      incident.audioFilename = req.file.filename;
      incident.audioUrl = audioUrl;
      incident.audioSize = req.file.size;
      incident.audioUploadedAt = new Date().toISOString();
    }

    console.log('AUDIO SAVED SUCCESSFULLY', {
      alertId,
      incidentId,
      filename: req.file.filename,
      audioUrl,
      size: req.file.size,
      path: req.file.path,
    });

    return res.status(201).json({
      status: 'OK',
      message: 'Audio saved successfully.',
      uploaded: true,
      alertId,
      incidentId,
      filename: req.file.filename,
      audioUrl,
      size: req.file.size,
    });
  });
});

// ------------------------------------------------------------
// GET INCIDENT AUDIO (filename + playable URL)
// ------------------------------------------------------------

app.get('/api/incidents/:incidentId/audio', (req, res) => {
  const incidentId = req.params.incidentId;
  const incident = incidents.get(incidentId);

  if (!incident || !incident.audioFilename) {
    return res.status(404).json({
      status: 'ERROR',
      message: 'No audio found for this incident.',
      incidentId,
    });
  }

  return res.status(200).json({
    incidentId,
    audioUrl: incident.audioUrl || `/uploads/${incident.audioFilename}`,
    filename: incident.audioFilename,
  });
});

// ------------------------------------------------------------
// ERROR HANDLER
// ------------------------------------------------------------

app.use((err, req, res, next) => {
  if (res.headersSent) {
    return next(err);
  }

  if (err instanceof multer.MulterError) {
    const tooLarge = err.code === 'LIMIT_FILE_SIZE';

    console.error('MULTER ERROR:', err.code, err.message);

    return res.status(tooLarge ? 413 : 400).json({
      status: 'ERROR',
      message: tooLarge
        ? 'Audio exceeds the 10 MB limit.'
        : `Invalid upload: ${err.message}`,
    });
  }

  if (err) {
    console.error('SERVER ERROR:', err.message);

    return res.status(400).json({
      status: 'ERROR',
      message: err.message || 'Request failed.',
    });
  }

  next();
});

// ------------------------------------------------------------
// SOCKET.IO CONNECTIONS
// ------------------------------------------------------------

io.on('connection', (socket) => {
  console.log('Client connected:', socket.id);

  socket.on('sos-location-update', (data) => {
    if (!data || typeof data !== 'object') {
      return;
    }

    recordLocationUpdate({
      incidentId: data.incidentId,
      alertId: data.alertId,
      location: data.location,
      timestamp: data.timestamp,
    });

    console.log('SOCKET LOCATION UPDATE:', {
      incidentId: data.incidentId ?? null,
      alertId: data.alertId ?? null,
      location: data.location ?? null,
      timestamp: data.timestamp ?? null,
    });

    socket.broadcast.emit('sos-location-update', data);
  });

  socket.on('sos-ended', (data) => {
    const incidentId =
      typeof data?.incidentId === 'string' && data.incidentId.trim().length > 0
        ? data.incidentId.trim()
        : null;

    if (incidentId && incidents.has(incidentId)) {
      const incident = incidents.get(incidentId);
      incident.status = 'ended';
      incident.lastUpdatedAt =
        typeof data?.timestamp === 'string' && data.timestamp.trim().length > 0
          ? data.timestamp
          : new Date().toISOString();
    }

    console.log('SOCKET SOS ENDED:', {
      incidentId: data?.incidentId ?? null,
      alertId: data?.alertId ?? null,
      timestamp: data?.timestamp ?? null,
    });

    socket.broadcast.emit('sos-ended', data ?? {});
  });

  socket.on('disconnect', (reason) => {
    console.log('Client disconnected:', socket.id, 'Reason:', reason);
  });
});

// ------------------------------------------------------------
// START SERVER
// ------------------------------------------------------------

server.listen(PORT, '0.0.0.0', () => {
  console.log(`Whisper Shield backend running on port ${PORT}`);
  console.log(`Audio storage folder: ${UPLOAD_DIR}`);
});
