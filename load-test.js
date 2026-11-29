// BrewQueue load test for the live demo
//
// Run (from the laptop, no Wi-Fi needed - traffic goes over the host-only network):
//   k6 run load-test.js
//   k6 run -e INGRESS_IP=192.168.56.200 -e PEAK_VUS=300 load-test.js
//
// Load stages run for 60 seconds.

import http from 'k6/http';
import { check, sleep } from 'k6';
import { Counter } from 'k6/metrics';

const HOST = __ENV.HOST || 'brewqueue.local';
const INGRESS_IP = __ENV.INGRESS_IP || '192.168.56.200'; // MetalLB IP or a node IP
const PEAK_VUS = parseInt(__ENV.PEAK_VUS || '400');
const BASE = `http://${HOST}`;

// Weighted traffic: the menu is browsed far more often than payments happen
const ROUTES = [
  { path: '/menu', weight: 50 },
  { path: '/orders', weight: 30 },
  { path: '/payments', weight: 15 },
  { path: '/notifications', weight: 5 },
];

const podsSeen = new Counter('responses_by_pod');

export const options = {
  // Resolve brewqueue.local without touching /etc/hosts
  hosts: { [HOST]: INGRESS_IP },
  stages: [
    { duration: '5s', target: 10 },            // warm-up
    { duration: '10s', target: PEAK_VUS / 2 }, // ramp
    { duration: '10s', target: PEAK_VUS },     // reach peak
    { duration: '25s', target: PEAK_VUS },     // sustain peak
    { duration: '10s', target: 0 },            // cool-down
  ],
  thresholds: {
    http_req_failed: ['rate<0.01'],         // less than 1% errors
    http_req_duration: ['p(95)<500'],       // 95% of requests under 500 ms
  },
  summaryTrendStats: ['avg', 'p(90)', 'p(95)', 'max'],
};

function pickRoute() {
  let r = Math.random() * 100;
  for (const route of ROUTES) {
    if ((r -= route.weight) < 0) return route.path;
  }
  return ROUTES[0].path;
}

export default function () {
  const path = pickRoute();
  const res = http.get(`${BASE}${path}`, { tags: { route: path } });

  const ok = check(res, {
    'status is 200': (r) => r.status === 200,
    'has served_by': (r) => r.status === 200 && r.json('served_by') !== undefined,
  });

  if (ok) {
    podsSeen.add(1, { pod: res.json('served_by'), route: path });
  }

  sleep(0.05);
}

// Quick health check of all services before the load starts
export function setup() {
  for (const { path } of ROUTES) {
    const res = http.get(`${BASE}${path}/up`);
    if (res.status !== 200) {
      throw new Error(`${path}/up returned ${res.status} - is the cluster ready?`);
    }
  }
}
