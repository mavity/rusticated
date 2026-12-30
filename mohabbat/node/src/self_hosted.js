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
    if (len <= 1) return o;
    const cmp = typeof comparefn === 'function' ? comparefn : null;
    const defined = [];
    let undefCount = 0;
    for (let i = 0; i < len; i++) {
      const v = o[i];
      if (v === undefined) undefCount++;
      else defined.push(v);
    }
    function lt(a, b) {
      if (cmp) return Number(cmp(a, b)) > 0;
      const sa = String(a);
      const sb = String(b);
      return sa > sb;
    }
    function mergeSort(arr) {
      const n = arr.length;
      if (n <= 1) return arr;
      const mid = n >> 1;
      const left = mergeSort(arr.slice(0, mid));
      const right = mergeSort(arr.slice(mid));
      const res = new Array(n);
      let i = 0, j = 0, k = 0;
      while (i < left.length && j < right.length) {
        if (lt(left[i], right[j])) res[k++] = right[j++];
        else res[k++] = left[i++];
      }
      while (i < left.length) res[k++] = left[i++];
      while (j < right.length) res[k++] = right[j++];
      return res;
    }
    const sorted = mergeSort(defined);
    for (let i = 0; i < sorted.length; i++) o[i] = sorted[i];
    for (let i = 0; i < undefCount; i++) o[sorted.length + i] = undefined;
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

  Promise.race = function race(items) {
    return new Promise((resolve, reject) => {
      const list = Array.from(items || []);
      for (let i = 0; i < list.length; i++) {
        Promise.resolve(list[i]).then(resolve, reject);
      }
    });
  };

  Promise.allSettled = function allSettled(items) {
    return new Promise((resolve) => {
      const list = Array.from(items || []);
      const total = list.length;
      if (total === 0) { resolve([]); return; }
      const results = new Array(total);
      let remaining = total;
      function attach(idx, item) {
        Promise.resolve(item).then(
          (value) => {
            results[idx] = { status: 'fulfilled', value };
            if (--remaining === 0) resolve(results);
          },
          (reason) => {
            results[idx] = { status: 'rejected', reason };
            if (--remaining === 0) resolve(results);
          }
        );
      }
      for (let i = 0; i < total; i++) attach(i, list[i]);
    });
  };

  Promise.any = function any(items) {
    return new Promise((resolve, reject) => {
      const list = Array.from(items || []);
      const total = list.length;
      if (total === 0) {
        reject(new AggregateError([], 'All promises were rejected'));
        return;
      }
      const errors = new Array(total);
      let remaining = total;
      function attach(idx, item) {
        Promise.resolve(item).then(
          resolve,
          (err) => {
            errors[idx] = err;
            if (--remaining === 0) {
              reject(new AggregateError(errors, 'All promises were rejected'));
            }
          }
        );
      }
      for (let i = 0; i < total; i++) attach(i, list[i]);
    });
  };

  Promise.withResolvers = function withResolvers() {
    let resolve, reject;
    const promise = new Promise((res, rej) => { resolve = res; reject = rej; });
    return { promise, resolve, reject };
  };

  // WeakMap / WeakSet (object-keyed collections)
  class WeakMap {
    constructor(entries) {
      this._keys = [];
      this._vals = [];
      if (entries != null) {
        const list = Array.from(entries);
        for (let i = 0; i < list.length; i++) this.set(list[i][0], list[i][1]);
      }
    }
    _checkKey(k) {
      if (k === null || (typeof k !== 'object' && typeof k !== 'function')) {
        throw new TypeError('Invalid value used as weak map key');
      }
    }
    set(k, v) {
      this._checkKey(k);
      for (let i = 0; i < this._keys.length; i++) {
        if (this._keys[i] === k) { this._vals[i] = v; return this; }
      }
      this._keys.push(k);
      this._vals.push(v);
      return this;
    }
    get(k) {
      for (let i = 0; i < this._keys.length; i++) if (this._keys[i] === k) return this._vals[i];
      return undefined;
    }
    has(k) {
      for (let i = 0; i < this._keys.length; i++) if (this._keys[i] === k) return true;
      return false;
    }
    delete(k) {
      for (let i = 0; i < this._keys.length; i++) {
        if (this._keys[i] === k) { this._keys.splice(i, 1); this._vals.splice(i, 1); return true; }
      }
      return false;
    }
  }
  globalThis.WeakMap = WeakMap;

  class WeakSet {
    constructor(values) {
      this._vals = [];
      if (values != null) {
        const list = Array.from(values);
        for (let i = 0; i < list.length; i++) this.add(list[i]);
      }
    }
    _checkVal(v) {
      if (v === null || (typeof v !== 'object' && typeof v !== 'function')) {
        throw new TypeError('Invalid value used in weak set');
      }
    }
    add(v) {
      this._checkVal(v);
      for (let i = 0; i < this._vals.length; i++) if (this._vals[i] === v) return this;
      this._vals.push(v);
      return this;
    }
    has(v) {
      for (let i = 0; i < this._vals.length; i++) if (this._vals[i] === v) return true;
      return false;
    }
    delete(v) {
      for (let i = 0; i < this._vals.length; i++) {
        if (this._vals[i] === v) { this._vals.splice(i, 1); return true; }
      }
      return false;
    }
  }
  globalThis.WeakSet = WeakSet;

  // Complete Reflect API
  if (typeof Reflect !== 'undefined') {
    Reflect.get = function get(target, key) { return target[key]; };
    Reflect.set = function set(target, key, val) { target[key] = val; return true; };
    Reflect.has = function has(target, key) { return key in target; };
    Reflect.deleteProperty = function deleteProperty(target, key) { return delete target[key]; };
    Reflect.getPrototypeOf = function getPrototypeOf(target) { return Object.getPrototypeOf(target); };
    Reflect.setPrototypeOf = function setPrototypeOf(target, proto) { Object.setPrototypeOf(target, proto); return true; };
    Reflect.defineProperty = function defineProperty(target, key, desc) { Object.defineProperty(target, key, desc); return true; };
    Reflect.getOwnPropertyDescriptor = function getOwnPropertyDescriptor(target, key) { return Object.getOwnPropertyDescriptor(target, key); };
    Reflect.apply = function apply(fn, thisArg, args) { return fn.apply(thisArg, args); };
    Reflect.construct = function construct(Ctor, args) { return new Ctor(...(args || [])); };
    Reflect.isExtensible = function isExtensible(target) { return Object.isExtensible(target); };
    Reflect.preventExtensions = function preventExtensions(target) { Object.preventExtensions(target); return true; };
  }

  // Object.defineProperties / getOwnPropertyDescriptors / seal / preventExtensions / isFrozen / isSealed / isExtensible
  const __nonExtensible = new WeakSet();
  const __sealed = new WeakSet();
  const __frozen = new WeakSet();
  const __nativeFreeze = Object.freeze;
  Object.freeze = function freeze(obj) {
    if (obj && (typeof obj === 'object' || typeof obj === 'function')) {
      __nonExtensible.add(obj);
      __sealed.add(obj);
      __frozen.add(obj);
    }
    return __nativeFreeze ? __nativeFreeze(obj) : obj;
  };
  Object.seal = function seal(obj) {
    if (obj && (typeof obj === 'object' || typeof obj === 'function')) {
      __nonExtensible.add(obj);
      __sealed.add(obj);
    }
    return obj;
  };
  Object.preventExtensions = function preventExtensions(obj) {
    if (obj && (typeof obj === 'object' || typeof obj === 'function')) __nonExtensible.add(obj);
    return obj;
  };
  Object.isExtensible = function isExtensible(obj) {
    if (!obj || (typeof obj !== 'object' && typeof obj !== 'function')) return false;
    return !__nonExtensible.has(obj);
  };
  Object.isSealed = function isSealed(obj) {
    if (!obj || (typeof obj !== 'object' && typeof obj !== 'function')) return true;
    return __sealed.has(obj);
  };
  Object.isFrozen = function isFrozen(obj) {
    if (!obj || (typeof obj !== 'object' && typeof obj !== 'function')) return true;
    return __frozen.has(obj);
  };
  Object.defineProperties = function defineProperties(obj, props) {
    const keys = Object.keys(props);
    for (let i = 0; i < keys.length; i++) Object.defineProperty(obj, keys[i], props[keys[i]]);
    return obj;
  };
  Object.getOwnPropertyDescriptors = function getOwnPropertyDescriptors(obj) {
    const out = {};
    const keys = Object.getOwnPropertyNames(obj);
    for (let i = 0; i < keys.length; i++) out[keys[i]] = Object.getOwnPropertyDescriptor(obj, keys[i]);
    return out;
  };

  // JSON.parse reviver + JSON.stringify replacer/space/toJSON/cycle-detection
  if (typeof JSON !== 'undefined') {
    const __nativeParse = JSON.parse;
    const __nativeStringify = JSON.stringify;
    function walkRevive(holder, name, reviver) {
      const val = holder[name];
      if (val && typeof val === 'object') {
        if (Array.isArray(val)) {
          for (let i = 0; i < val.length; i++) {
            const next = walkRevive(val, String(i), reviver);
            if (next === undefined) delete val[i];
            else val[i] = next;
          }
        } else {
          const ks = Object.keys(val);
          for (let i = 0; i < ks.length; i++) {
            const next = walkRevive(val, ks[i], reviver);
            if (next === undefined) delete val[ks[i]];
            else val[ks[i]] = next;
          }
        }
      }
      return reviver.call(holder, name, val);
    }
    JSON.parse = function parse(text, reviver) {
      const parsed = __nativeParse(text);
      if (typeof reviver !== 'function') return parsed;
      return walkRevive({ '': parsed }, '', reviver);
    };
    function escJsonStr(s) {
      let out = '"';
      for (let i = 0; i < s.length; i++) {
        const c = s.charCodeAt(i);
        if (c === 0x22) out += '\\"';
        else if (c === 0x5c) out += '\\\\';
        else if (c === 0x08) out += '\\b';
        else if (c === 0x0c) out += '\\f';
        else if (c === 0x0a) out += '\\n';
        else if (c === 0x0d) out += '\\r';
        else if (c === 0x09) out += '\\t';
        else if (c < 0x20) out += '\\u' + c.toString(16).padStart(4, '0');
        else out += s[i];
      }
      return out + '"';
    }
    JSON.stringify = function stringify(value, replacer, space) {
      if (replacer == null && space == null && (value == null || typeof value !== 'object')) {
        if (typeof value === 'undefined' || typeof value === 'function' || typeof value === 'symbol') return undefined;
        return __nativeStringify(value);
      }
      let indent = '';
      if (typeof space === 'number') {
        const n = Math.min(10, Math.max(0, Math.floor(space)));
        indent = ' '.repeat(n);
      } else if (typeof space === 'string') {
        indent = space.slice(0, 10);
      }
      const repFn = typeof replacer === 'function' ? replacer : null;
      const repList = Array.isArray(replacer) ? replacer.map(String) : null;
      const stack = [];
      function ser(holder, key, depth) {
        let v = holder[key];
        if (v && typeof v === 'object' && typeof v.toJSON === 'function') {
          v = v.toJSON(key);
        }
        if (repFn) v = repFn.call(holder, key, v);
        if (v === null) return 'null';
        const t = typeof v;
        if (t === 'boolean') return v ? 'true' : 'false';
        if (t === 'number') return Number.isFinite(v) ? String(v) : 'null';
        if (t === 'string') return escJsonStr(v);
        if (t === 'bigint') throw new TypeError('Do not know how to serialize a BigInt');
        if (t !== 'object') return undefined;
        for (let si = 0; si < stack.length; si++) {
          if (stack[si] === v) throw new TypeError('Converting circular structure to JSON');
        }
        stack.push(v);
        const childIndent = indent ? '\n' + indent.repeat(depth + 1) : '';
        const closeIndent = indent ? '\n' + indent.repeat(depth) : '';
        const colon = indent ? ': ' : ':';
        let res;
        if (Array.isArray(v)) {
          if (v.length === 0) {
            res = '[]';
          } else {
            const parts = [];
            for (let i = 0; i < v.length; i++) {
              const s = ser(v, String(i), depth + 1);
              parts.push(s === undefined ? 'null' : s);
            }
            res = '[' + childIndent + parts.join(',' + childIndent) + closeIndent + ']';
          }
        } else {
          const ks = repList || Object.keys(v);
          const parts = [];
          for (let i = 0; i < ks.length; i++) {
            const k = ks[i];
            if (!(k in v)) continue;
            const s = ser(v, k, depth + 1);
            if (s !== undefined) parts.push(escJsonStr(k) + colon + s);
          }
          res = parts.length === 0 ? '{}' : '{' + childIndent + parts.join(',' + childIndent) + closeIndent + '}';
        }
        stack.pop();
        return res;
      }
      return ser({ '': value }, '', 0);
    };
  }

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

  // Array.prototype.indexOf / lastIndexOf / includes with fromIndex & SameValueZero
  Array.prototype.indexOf = function indexOf(search, fromIndex) {
    if (this == null) throw new TypeError('Array.prototype.indexOf called on null or undefined');
    const o = Object(this);
    const len = toLength(o.length);
    if (len === 0) return -1;
    let n = fromIndex !== undefined ? Math.trunc(Number(fromIndex)) : 0;
    if (Number.isNaN(n)) n = 0;
    if (n >= len) return -1;
    let k = n >= 0 ? n : Math.max(len + n, 0);
    for (; k < len; k++) {
      if (k in o && o[k] === search) return k;
    }
    return -1;
  };
  Array.prototype.lastIndexOf = function lastIndexOf(search, fromIndex) {
    if (this == null) throw new TypeError('Array.prototype.lastIndexOf called on null or undefined');
    const o = Object(this);
    const len = toLength(o.length);
    if (len === 0) return -1;
    let n = arguments.length >= 2 ? Math.trunc(Number(fromIndex)) : len - 1;
    if (Number.isNaN(n)) n = 0;
    let k = n >= 0 ? Math.min(n, len - 1) : len + n;
    for (; k >= 0; k--) {
      if (k in o && o[k] === search) return k;
    }
    return -1;
  };
  Array.prototype.includes = function includes(search, fromIndex) {
    if (this == null) throw new TypeError('Array.prototype.includes called on null or undefined');
    const o = Object(this);
    const len = toLength(o.length);
    if (len === 0) return false;
    let n = fromIndex !== undefined ? Math.trunc(Number(fromIndex)) : 0;
    if (Number.isNaN(n)) n = 0;
    let k = n >= 0 ? n : Math.max(len + n, 0);
    for (; k < len; k++) {
      const v = o[k];
      if (v === search || (Number.isNaN(v) && Number.isNaN(search))) return true;
    }
    return false;
  };

  // Date.prototype calendar setters & string formatters
  if (typeof Date !== 'undefined' && Date.prototype) {
    const dp = Date.prototype;
    const DAYS = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
    const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
    function pad2(n) { return n < 10 ? '0' + n : String(n); }
    dp.setUTCFullYear = function setUTCFullYear(y, m, d) {
      const curM = arguments.length >= 2 ? Number(m) : this.getUTCMonth();
      const curD = arguments.length >= 3 ? Number(d) : this.getUTCDate();
      return this.setTime(Date.UTC(Number(y), curM, curD, this.getUTCHours(), this.getUTCMinutes(), this.getUTCSeconds(), this.getUTCMilliseconds()));
    };
    dp.setFullYear = dp.setUTCFullYear;
    dp.setUTCMonth = function setUTCMonth(m, d) {
      const curD = arguments.length >= 2 ? Number(d) : this.getUTCDate();
      return this.setTime(Date.UTC(this.getUTCFullYear(), Number(m), curD, this.getUTCHours(), this.getUTCMinutes(), this.getUTCSeconds(), this.getUTCMilliseconds()));
    };
    dp.setMonth = dp.setUTCMonth;
    dp.setUTCDate = function setUTCDate(d) {
      return this.setTime(Date.UTC(this.getUTCFullYear(), this.getUTCMonth(), Number(d), this.getUTCHours(), this.getUTCMinutes(), this.getUTCSeconds(), this.getUTCMilliseconds()));
    };
    dp.setDate = dp.setUTCDate;
    dp.setUTCHours = function setUTCHours(h, min, s, ms) {
      const curMin = arguments.length >= 2 ? Number(min) : this.getUTCMinutes();
      const curS = arguments.length >= 3 ? Number(s) : this.getUTCSeconds();
      const curMs = arguments.length >= 4 ? Number(ms) : this.getUTCMilliseconds();
      return this.setTime(Date.UTC(this.getUTCFullYear(), this.getUTCMonth(), this.getUTCDate(), Number(h), curMin, curS, curMs));
    };
    dp.setHours = dp.setUTCHours;
    dp.setUTCMinutes = function setUTCMinutes(min, s, ms) {
      const curS = arguments.length >= 2 ? Number(s) : this.getUTCSeconds();
      const curMs = arguments.length >= 3 ? Number(ms) : this.getUTCMilliseconds();
      return this.setTime(Date.UTC(this.getUTCFullYear(), this.getUTCMonth(), this.getUTCDate(), this.getUTCHours(), Number(min), curS, curMs));
    };
    dp.setMinutes = dp.setUTCMinutes;
    dp.setUTCSeconds = function setUTCSeconds(s, ms) {
      const curMs = arguments.length >= 2 ? Number(ms) : this.getUTCMilliseconds();
      return this.setTime(Date.UTC(this.getUTCFullYear(), this.getUTCMonth(), this.getUTCDate(), this.getUTCHours(), this.getUTCMinutes(), Number(s), curMs));
    };
    dp.setSeconds = dp.setUTCSeconds;
    dp.setUTCMilliseconds = function setUTCMilliseconds(ms) {
      return this.setTime(Date.UTC(this.getUTCFullYear(), this.getUTCMonth(), this.getUTCDate(), this.getUTCHours(), this.getUTCMinutes(), this.getUTCSeconds(), Number(ms)));
    };
    dp.setMilliseconds = dp.setUTCMilliseconds;
    dp.toDateString = function toDateString() {
      if (Number.isNaN(this.getTime())) return 'Invalid Date';
      return DAYS[this.getUTCDay()] + ' ' + MONTHS[this.getUTCMonth()] + ' ' + pad2(this.getUTCDate()) + ' ' + this.getUTCFullYear();
    };
    dp.toTimeString = function toTimeString() {
      if (Number.isNaN(this.getTime())) return 'Invalid Date';
      return pad2(this.getUTCHours()) + ':' + pad2(this.getUTCMinutes()) + ':' + pad2(this.getUTCSeconds()) + ' GMT+0000 (Coordinated Universal Time)';
    };
  }
})();
