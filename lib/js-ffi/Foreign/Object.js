// Prototype-pollution-safe Foreign.Object FFI for Node.js and Browser.
// Uses plain `{}` objects (preserving Object.prototype so libraries such as
// Halogen.VDom can call `obj.hasOwnProperty(k)`), while `setOwn` uses
// Object.defineProperty for "__proto__" and `hasOwn.call` checks own keys so
// "__proto__", "constructor", and "toString" round-trip losslessly.

const hasOwn = Object.prototype.hasOwnProperty;

function setOwn(m, k, v) {
  if (k === "__proto__") {
    Object.defineProperty(m, k, {
      value: v,
      writable: true,
      enumerable: true,
      configurable: true,
    });
  } else {
    m[k] = v;
  }
}

export function _newObj() {
  return {};
}

export function _pokeObj(k) {
  return function (v) {
    return function (m) {
      return function () {
        setOwn(m, k, v);
        return m;
      };
    };
  };
}

export function _deleteObj(k) {
  return function (m) {
    return function () {
      delete m[k];
      return m;
    };
  };
}

export function _copySTObj(m) {
  return function () {
    const r = {};
    for (const k in m) {
      if (hasOwn.call(m, k)) {
        setOwn(r, k, m[k]);
      }
    }
    return r;
  };
}
export { _copySTObj as _copyST };

export const empty = Object.freeze({});

export function runST(f) {
  return f();
}

export function _fmapObject(m0, f) {
  const m = {};
  for (const k in m0) {
    if (hasOwn.call(m0, k)) {
      setOwn(m, k, f(m0[k]));
    }
  }
  return m;
}

export function _mapWithKey(m0, f) {
  const m = {};
  for (const k in m0) {
    if (hasOwn.call(m0, k)) {
      setOwn(m, k, f(k)(m0[k]));
    }
  }
  return m;
}

export function _foldM(bind) {
  return function (f) {
    return function (mz) {
      return function (m) {
        let acc = mz;
        function g(k) {
          return function (z) {
            return f(z)(k)(m[k]);
          };
        }
        for (const k in m) {
          if (hasOwn.call(m, k)) {
            acc = bind(acc)(g(k));
          }
        }
        return acc;
      };
    };
  };
}

export function _foldSCObject(m, z, f, fromMaybe) {
  let acc = z;
  const sentinel = Symbol("nothing");
  for (const k in m) {
    if (hasOwn.call(m, k)) {
      const maybeR = f(acc)(k)(m[k]);
      const r = fromMaybe(sentinel)(maybeR);
      if (r === sentinel) return acc;
      acc = r;
    }
  }
  return acc;
}

export function all(f) {
  return function (m) {
    for (const k in m) {
      if (hasOwn.call(m, k) && !f(k)(m[k])) return false;
    }
    return true;
  };
}

export function size(m) {
  let s = 0;
  for (const k in m) {
    if (hasOwn.call(m, k)) {
      ++s;
    }
  }
  return s;
}

export function _lookup(no, yes, k, m) {
  return hasOwn.call(m, k) ? yes(m[k]) : no;
}

export function _lookupST(no, yes, k, m) {
  return function () {
    return hasOwn.call(m, k) ? yes(m[k]) : no;
  };
}

export function toArrayWithKey(f) {
  return function (m) {
    const r = [];
    for (const k in m) {
      if (hasOwn.call(m, k)) {
        r.push(f(k)(m[k]));
      }
    }
    return r;
  };
}

export const keys = Object.keys;
