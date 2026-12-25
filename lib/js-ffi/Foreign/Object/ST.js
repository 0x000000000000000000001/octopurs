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

const newImpl = function () {
  return Object.create(null);
};
export { newImpl };

export function peekImpl(just) {
  return function (nothing) {
    return function (k) {
      return function (m) {
        return function () {
          return hasOwn.call(m, k) ? just(m[k]) : nothing;
        };
      };
    };
  };
}

export function pokeImpl(k) {
  return function (v) {
    return function (m) {
      return function () {
        setOwn(m, k, v);
        return m;
      };
    };
  };
}
export { pokeImpl as poke };

const deleteImpl = function (k) {
  return function (m) {
    return function () {
      delete m[k];
      return m;
    };
  };
};
export { deleteImpl };
