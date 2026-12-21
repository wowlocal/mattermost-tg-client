// Shared logic for the "Печати" app: locations, collected set, distance helpers.
(function () {
  var C = { R: 6371000 };
  function rad(d) { return d * Math.PI / 180; }
  window.stampDist = function (lat1, lng1, lat2, lng2) {
    var dLat = rad(lat2 - lat1), dLng = rad(lng2 - lng1);
    var a = Math.sin(dLat / 2) * Math.sin(dLat / 2) +
      Math.cos(rad(lat1)) * Math.cos(rad(lat2)) * Math.sin(dLng / 2) * Math.sin(dLng / 2);
    return 2 * C.R * Math.asin(Math.sqrt(a));
  };
  window.stampGot = {
    key: "stamps.got.v1",
    all: function () {
      try { var v = JSON.parse(localStorage.getItem(this.key) || "{}"); return v && typeof v === "object" ? v : {}; } catch (e) { return {}; }
    },
    has: function (id) { return !!this.all()[id]; },
    toggle: function (id) {
      var v = this.all();
      if (v[id]) delete v[id]; else v[id] = Date.now();
      try { localStorage.setItem(this.key, JSON.stringify(v)); } catch (e) {}
      return !!v[id];
    },
    count: function () { return Object.keys(this.all()).length; }
  };
  window.stampGeo = {
    key: "stamps.geo.v1",
    get: function () {
      try { var g = JSON.parse(localStorage.getItem(this.key) || "null"); return g && typeof g.lat === "number" ? g : null; } catch (e) { return null; }
    },
    set: function (lat, lng, src) {
      var g = { lat: lat, lng: lng, src: src, at: Date.now() };
      try { localStorage.setItem(this.key, JSON.stringify(g)); } catch (e) {}
      return g;
    }
  };
  window.stampFmt = function (m) {
    if (m < 1000) return Math.max(10, Math.round(m / 10) * 10) + " м";
    if (m < 10000) return (Math.round(m / 100) / 10).toFixed(1).replace(".", ",") + " км";
    return Math.round(m / 1000) + " км";
  };
  window.stampWalk = function (m) {
    var mins = Math.round(m / 80);
    if (mins < 1) return "меньше минуты пешком";
    if (mins < 60) return "~" + mins + " мин пешком";
    var h = Math.floor(mins / 60), r = mins % 60;
    return "~" + h + " ч " + (r ? r + " мин" : "").trim() + " пешком";
  };
  // nearest points (all points, excluding collected when asked)
  window.stampNearest = function (lat, lng, opts) {
    opts = opts || {};
    var skip = opts.skipGot ? window.stampGot.all() : {};
    var res = [];
    var pts = window.STAMP_POINTS || [];
    for (var i = 0; i < pts.length; i++) {
      var p = pts[i];
      if (skip[p[0]]) continue;
      res.push({ id: p[0], name: p[1], addr: p[2], where: p[3], hours: p[4], lat: p[5], lng: p[6],
        dist: window.stampDist(lat, lng, p[5], p[6]) });
    }
    res.sort(function (a, b) { return a.dist - b.dist; });
    return res.slice(0, opts.n || 3);
  };
  window.stampRoute = function (p) {
    return "https://2gis.by/directions/points/%7C" + Number(p.lng).toFixed(6) + "%2C" + Number(p.lat).toFixed(6);
  };
})();
