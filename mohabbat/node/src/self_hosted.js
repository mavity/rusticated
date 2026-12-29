// Self-hosted higher-order builtins so callbacks invoking synchronous I/O
// (e.g., `files.map(f => fs.readFileSync(f))`) remain at Rust VM depth 1
// and suspend cleanly on Mohabbat's async Overlapped ABI.
(function () {
  'use strict';

  function checkCallable(fn) {
    if (typeof fn !== 'function') {
      throw new TypeError(String(fn) + ' is not a function');
    }
  }

  function toLength(val) {
    const n = Number(val);
    if (Number.isNaN(n) || n <= 0) return 0;
    return Math.min(Math.floor(n), 9007199254740991);
  }

  Array.prototype.forEach = function forEach(callback, thisArg) {
    if (this == null) throw new TypeError('Array.prototype.forEach called on null or undefined');
    checkCallable(callback);
    const o = Object(this);
    const len = toLength(o.length);
    for (let i = 0; i < len; i++) {
      if (i in o) {
        if (thisArg === undefined) callback(o[i], i, o);
        else callback.call(thisArg, o[i], i, o);
      }
    }
  };

  Array.prototype.map = function map(callback, thisArg) {
    if (this == null) throw new TypeError('Array.prototype.map called on null or undefined');
    checkCallable(callback);
    const o = Object(this);
    const len = toLength(o.length);
    const res = new Array(len);
    for (let i = 0; i < len; i++) {
      if (i in o) {
        res[i] = thisArg === undefined ? callback(o[i], i, o) : callback.call(thisArg, o[i], i, o);
      }
    }
    return res;
  };

  Array.prototype.filter = function filter(callback, thisArg) {
    if (this == null) throw new TypeError('Array.prototype.filter called on null or undefined');
    checkCallable(callback);
    const o = Object(this);
    const len = toLength(o.length);
    const res = [];
    for (let i = 0; i < len; i++) {
      if (i in o) {
        const val = o[i];
        const ok = thisArg === undefined ? callback(val, i, o) : callback.call(thisArg, val, i, o);
        if (ok) res.push(val);
      }
    }
    return res;
  };

  Array.prototype.reduce = function reduce(callback, initialValue) {
    if (this == null) throw new TypeError('Array.prototype.reduce called on null or undefined');
    checkCallable(callback);
    const o = Object(this);
    const len = toLength(o.length);
    let k = 0;
    let acc;
    if (arguments.length >= 2) {
      acc = initialValue;
    } else {
      while (k < len && !(k in o)) k++;
      if (k >= len) throw new TypeError('Reduce of empty array with no initial value');
      acc = o[k++];
    }
    for (; k < len; k++) {
      if (k in o) acc = callback(acc, o[k], k, o);
    }
    return acc;
  };

  Array.prototype.reduceRight = function reduceRight(callback, initialValue) {
    if (this == null) throw new TypeError('Array.prototype.reduceRight called on null or undefined');
    checkCallable(callback);
    const o = Object(this);
    const len = toLength(o.length);
    let k = len - 1;
    let acc;
    if (arguments.length >= 2) {
      acc = initialValue;
    } else {
      while (k >= 0 && !(k in o)) k--;
      if (k < 0) throw new TypeError('Reduce of empty array with no initial value');
      acc = o[k--];
    }
    for (; k >= 0; k--) {
      if (k in o) acc = callback(acc, o[k], k, o);
    }
    return acc;
  };

  Array.prototype.some = function some(callback, thisArg) {
    if (this == null) throw new TypeError('Array.prototype.some called on null or undefined');
    checkCallable(callback);
    const o = Object(this);
    const len = toLength(o.length);
    for (let i = 0; i < len; i++) {
      if (i in o) {
        const ok = thisArg === undefined ? callback(o[i], i, o) : callback.call(thisArg, o[i], i, o);
        if (ok) return true;
      }
    }
    return false;
  };

  Array.prototype.every = function every(callback, thisArg) {
    if (this == null) throw new TypeError('Array.prototype.every called on null or undefined');
    checkCallable(callback);
    const o = Object(this);
    const len = toLength(o.length);
    for (let i = 0; i < len; i++) {
      if (i in o) {
        const ok = thisArg === undefined ? callback(o[i], i, o) : callback.call(thisArg, o[i], i, o);
        if (!ok) return false;
      }
    }
    return true;
  };

  Array.prototype.find = function find(callback, thisArg) {
    if (this == null) throw new TypeError('Array.prototype.find called on null or undefined');
    checkCallable(callback);
    const o = Object(this);
    const len = toLength(o.length);
    for (let i = 0; i < len; i++) {
      const val = o[i];
      const ok = thisArg === undefined ? callback(val, i, o) : callback.call(thisArg, val, i, o);
      if (ok) return val;
    }
    return undefined;
  };

  Array.prototype.findIndex = function findIndex(callback, thisArg) {
    if (this == null) throw new TypeError('Array.prototype.findIndex called on null or undefined');
    checkCallable(callback);
    const o = Object(this);
    const len = toLength(o.length);
    for (let i = 0; i < len; i++) {
      const ok = thisArg === undefined ? callback(o[i], i, o) : callback.call(thisArg, o[i], i, o);
      if (ok) return i;
    }
    return -1;
  };

  Array.prototype.flatMap = function flatMap(callback, thisArg) {
    if (this == null) throw new TypeError('Array.prototype.flatMap called on null or undefined');
    checkCallable(callback);
    const o = Object(this);
    const len = toLength(o.length);
    const res = [];
    for (let i = 0; i < len; i++) {
      if (i in o) {
        const mapped = thisArg === undefined ? callback(o[i], i, o) : callback.call(thisArg, o[i], i, o);
        if (Array.isArray(mapped)) {
          for (let j = 0; j < mapped.length; j++) {
            if (j in mapped) res.push(mapped[j]);
          }
        } else {
          res.push(mapped);
        }
      }
    }
    return res;
  };

  Map.prototype.forEach = function forEach(callback, thisArg) {
    checkCallable(callback);
    for (const [k, v] of this.entries()) {
      if (thisArg === undefined) callback(v, k, this);
      else callback.call(thisArg, v, k, this);
    }
  };

  Set.prototype.forEach = function forEach(callback, thisArg) {
    checkCallable(callback);
    for (const v of this.values()) {
      if (thisArg === undefined) callback(v, v, this);
      else callback.call(thisArg, v, v, this);
    }
  };

  Array.prototype.sort = function sort(comparefn) {
    if (this == null) throw new TypeError('Array.prototype.sort called on null or undefined');
    const o = Object(this);
    const len = toLength(o.length);
    const cmp = typeof comparefn === 'function' ? comparefn : null;
    for (let i = 1; i < len; i++) {
      const key = o[i];
      let j = i - 1;
      while (j >= 0) {
        const cur = o[j];
        const gt = cmp ? (Number(cmp(cur, key)) > 0) : (String(cur) > String(key));
        if (!gt) break;
        o[j + 1] = cur;
        j--;
      }
      o[j + 1] = key;
    }
    return o;
  };

  const __nativeArrayFrom = Array.from;
  Array.from = function from(items, mapFn, thisArg) {
    const base = __nativeArrayFrom ? __nativeArrayFrom(items) : [];
    if (typeof mapFn !== 'function') return base;
    const out = new Array(base.length);
    for (let i = 0; i < base.length; i++) {
      out[i] = thisArg === undefined ? mapFn(base[i], i) : mapFn.call(thisArg, base[i], i);
    }
    return out;
  };

  Promise.all = function all(items) {
    return new Promise((resolve, reject) => {
      const list = Array.from(items || []);
      const total = list.length;
      if (total === 0) {
        resolve([]);
        return;
      }
      const results = new Array(total);
      let remaining = total;
      let done = false;
      function attach(idx, item) {
        const isProm = item != null && (
          Object.prototype.toString.call(item) === '[object Promise]' ||
          typeof item.then === 'function'
        );
        if (isProm) {
          item.then(
            (val) => {
              if (done) return;
              results[idx] = val;
              remaining--;
              if (remaining === 0) {
                done = true;
                resolve(results);
              }
            },
            (err) => {
              if (done) return;
              done = true;
              reject(err);
            }
          );
        } else {
          results[idx] = item;
          remaining--;
          if (remaining === 0) {
            done = true;
            resolve(results);
          }
        }
      }
      for (let i = 0; i < total; i++) {
        attach(i, list[i]);
      }
    });
  };

  globalThis.__mohabbatStringReplaceFn = function (str, search, fn, isAll) {
    const s = String(str);
    if (search instanceof RegExp) {
      const globalRe = isAll || (search.flags && search.flags.indexOf('g') >= 0);
      const re = new RegExp(search.source, search.flags || '');
      re.lastIndex = 0;
      let out = '';
      let last = 0;
      while (true) {
        const m = re.exec(s);
        if (!m) break;
        out += s.slice(last, m.index);
        const args = [];
        for (let k = 0; k < m.length; k++) args.push(m[k]);
        args.push(m.index, s);
        out += String(fn.apply(undefined, args));
        last = m.index + m[0].length;
        if (!globalRe) break;
        if (m[0].length === 0) {
          re.lastIndex = last + 1;
          if (re.lastIndex > s.length) break;
        }
      }
      out += s.slice(last);
      return out;
    }
    const needle = String(search);
    if (needle.length === 0) return String(fn('', 0, s)) + s;
    let out = '';
    let pos = 0;
    while (pos <= s.length) {
      const idx = s.indexOf(needle, pos);
      if (idx < 0) break;
      out += s.slice(pos, idx) + String(fn(needle, idx, s));
      pos = idx + needle.length;
      if (!isAll) break;
    }
    out += s.slice(pos);
    return out;
  };
})();
