'use strict';

function dispatchTouch(cdp, type, points) {
  return cdp.send('Input.dispatchTouchEvent', {
    type, touchPoints: points.map(([x, y], i) => ({x, y, id: i + 1}))
  });
}

async function dispatchSwipe(cdp, x0, y0, x1, y1, steps = 10) {
  await dispatchTouch(cdp, 'touchStart', [[x0, y0]]);
  for (let i = 1; i <= steps; i++) {
    const k = i / steps;
    await dispatchTouch(cdp, 'touchMove', [[
      Math.round(x0 + (x1 - x0) * k), Math.round(y0 + (y1 - y0) * k)
    ]]);
    await new Promise(resolve => setTimeout(resolve, 12));
  }
  await dispatchTouch(cdp, 'touchEnd', []);
}

module.exports = { dispatchSwipe, dispatchTouch };
