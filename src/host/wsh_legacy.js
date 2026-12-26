(function (g) {
  var OP = Object.prototype;
  var own = function (o, k) {
    return OP.hasOwnProperty.call(o, k);
  };
  var A = Array.prototype;
  var S = String.prototype;
  var F = Function.prototype;

  if (!Array.isArray) {
    Array.isArray = function (v) {
      return OP.toString.call(v) === '[object Array]';
    };
  }
  if (!F.bind) {
    F.bind = function (that) {
      var fn = this;
      var pre = A.slice.call(arguments, 1);
      return function () {
        return fn.apply(that, pre.concat(A.slice.call(arguments)));
      };
    };
  }
  if (!A.indexOf) {
    A.indexOf = function (x, from) {
      var n = this.length >>> 0;
      var i = Number(from) || 0;
      i = i < 0 ? Math.max(0, n + i) : i;
      for (; i < n; i++) {
        if (i in this && this[i] === x) return i;
      }
      return -1;
    };
  }
  if (!A.forEach) {
    A.forEach = function (fn, that) {
      for (var i = 0; i < this.length; i++) {
        if (i in this) fn.call(that, this[i], i, this);
      }
    };
  }
  if (!A.map) {
    A.map = function (fn, that) {
      var a = new Array(this.length);
      for (var i = 0; i < this.length; i++) {
        if (i in this) a[i] = fn.call(that, this[i], i, this);
      }
      return a;
    };
  }
  if (!A.filter) {
    A.filter = function (fn, that) {
      var a = [];
      for (var i = 0; i < this.length; i++) {
        if (i in this && fn.call(that, this[i], i, this)) a.push(this[i]);
      }
      return a;
    };
  }
  if (!A.some) {
    A.some = function (fn, that) {
      for (var i = 0; i < this.length; i++) {
        if (i in this && fn.call(that, this[i], i, this)) return true;
      }
      return false;
    };
  }
  if (!A.every) {
    A.every = function (fn, that) {
      for (var i = 0; i < this.length; i++) {
        if (i in this && !fn.call(that, this[i], i, this)) return false;
      }
      return true;
    };
  }
  if (!A.find) {
    A.find = function (fn, that) {
      for (var i = 0; i < this.length; i++) {
        if (fn.call(that, this[i], i, this)) return this[i];
      }
      return undefined;
    };
  }
  if (!A.includes) {
    A.includes = function (x) {
      return this.indexOf(x) >= 0;
    };
  }
  if (!S.trim) {
    S.trim = function () {
      return this.replace(/^\s+|\s+$/g, '');
    };
  }
  if (!S.startsWith) {
    S.startsWith = function (x) {
      return this.slice(0, x.length) === x;
    };
  }
  if (!S.endsWith) {
    S.endsWith = function (x) {
      return this.slice(this.length - x.length) === x;
    };
  }
  if (!S.includes) {
    S.includes = function (x) {
      return this.indexOf(x) >= 0;
    };
  }
  if (!S.replaceAll) {
    S.replaceAll = function (a, b) {
      return this.split(a).join(b);
    };
  }
  if (!S.padStart) {
    S.padStart = function (n, s) {
      var t = String(this);
      var fill = String(s || ' ');
      while (t.length < n) {
        t = fill.slice(0, Math.min(fill.length, n - t.length)) + t;
      }
      return t;
    };
  }
  if (!Object.keys) {
    Object.keys = function (o) {
      var a = [];
      for (var k in o) {
        if (own(o, k)) a.push(k);
      }
      return a;
    };
  }
  if (!Object.assign) {
    Object.assign = function (o) {
      for (var i = 1; i < arguments.length; i++) {
        var x = arguments[i];
        if (x == null) continue;
        for (var k in x) {
          if (own(x, k)) o[k] = x[k];
        }
      }
      return o;
    };
  }
  if (!Object.create) {
    Object.create = function (p) {
      if (p === null) return {};
      function Ctor() {}
      Ctor.prototype = p;
      return new Ctor();
    };
  }
  if (!Object.defineProperty) {
    Object.defineProperty = function (o, k, d) {
      o[k] = own(d, 'value') ? d.value : d.get();
      return o;
    };
  }
  if (!Date.now) {
    Date.now = function () {
      return new Date().getTime();
    };
  }
  if (typeof g.console === 'undefined') {
    g.console = {
      log: function () {},
      warn: function () {},
      error: function () {}
    };
  }
  if (typeof g.JSON === 'undefined') {
    var quote = function (s) {
      return (
        '"' +
        String(s).replace(/["\\\x00-\x1f\u2028\u2029]/g, function (c) {
          if (c === '"' || c === '\\') return '\\' + c;
          return '\\u' + ('0000' + c.charCodeAt(0).toString(16)).slice(-4);
        }) +
        '"'
      );
    };
    var stringify = function (v) {
      if (v === null) return 'null';
      var t = typeof v;
      if (t === 'string') return quote(v);
      if (t === 'number') return isFinite(v) ? String(v) : 'null';
      if (t === 'boolean') return v ? 'true' : 'false';
      if (t !== 'object') return undefined;
      var i;
      var k;
      var z;
      var parts = [];
      if (Array.isArray(v)) {
        for (i = 0; i < v.length; i++) {
          z = stringify(v[i]);
          parts.push(z === undefined ? 'null' : z);
        }
        return '[' + parts.join(',') + ']';
      }
      for (k in v) {
        if (own(v, k)) {
          z = stringify(v[k]);
          if (z !== undefined) parts.push(quote(k) + ':' + z);
        }
      }
      return '{' + parts.join(',') + '}';
    };
    var parse = function (text) {
      var s = String(text);
      var i = 0;
      function ws() {
        while (i < s.length && /[\t\n\r ]/.test(s.charAt(i))) i++;
      }
      function fail() {
        throw new Error('Invalid JSON at ' + i);
      }
      function str() {
        var out = '';
        var c;
        if (s.charAt(i++) !== '"') fail();
        while (i < s.length) {
          c = s.charAt(i++);
          if (c === '"') return out;
          if (c === '\\') {
            c = s.charAt(i++);
            if (c === 'u') {
              var h = s.slice(i, i + 4);
              if (!/^[a-f0-9]{4}$/i.test(h)) fail();
              out += String.fromCharCode(parseInt(h, 16));
              i += 4;
            } else {
              var m = { '"': '"', '\\': '\\', '/': '/', b: '\b', f: '\f', n: '\n', r: '\r', t: '\t' };
              if (!own(m, c)) fail();
              out += m[c];
            }
          } else {
            if (c.charCodeAt(0) < 32) fail();
            out += c;
          }
        }
        fail();
      }
      function val(depth) {
        if (depth > 256) fail();
        ws();
        var c = s.charAt(i);
        var v;
        var k;
        var m;
        if (c === '"') return str();
        if (c === '[') {
          i++;
          v = [];
          ws();
          if (s.charAt(i) === ']') {
            i++;
            return v;
          }
          for (;;) {
            v.push(val(depth + 1));
            ws();
            c = s.charAt(i++);
            if (c === ']') return v;
            if (c !== ',') fail();
          }
        }
        if (c === '{') {
          i++;
          v = {};
          ws();
          if (s.charAt(i) === '}') {
            i++;
            return v;
          }
          for (;;) {
            ws();
            k = str();
            if (k === '__proto__') fail();
            ws();
            if (s.charAt(i++) !== ':') fail();
            v[k] = val(depth + 1);
            ws();
            c = s.charAt(i++);
            if (c === '}') return v;
            if (c !== ',') fail();
          }
        }
        if (s.slice(i, i + 4) === 'null') {
          i += 4;
          return null;
        }
        if (s.slice(i, i + 4) === 'true') {
          i += 4;
          return true;
        }
        if (s.slice(i, i + 5) === 'false') {
          i += 5;
          return false;
        }
        m = /^-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?/.exec(s.slice(i));
        if (!m) fail();
        i += m[0].length;
        return Number(m[0]);
      }
      var res = val(0);
      ws();
      if (i !== s.length) fail();
      return res;
    };
    g.JSON = { parse: parse, stringify: stringify };
  }
})(this);
