// POST /api/discord-interact
// 디스코드 개발자 포털 → 일반 정보 → "상호작용 엔드포인트 URL"에 이 주소를 넣으면
// 의뢰자가 DM에서 [거래 수락] [거절] 버튼을 눌렀을 때 디스코드가 여기로 알려 줍니다.
// 필요한 환경변수: DISCORD_PUBLIC_KEY (개발자 포털 일반 정보의 "공개 키")
//
// 디스코드는 3초 안에 답이 없으면 "적시에 응답하지 않았어요"를 띄우므로,
// 서명만 확인하고 바로 "처리 중"(지연 응답)으로 답한 뒤 실제 처리는 응답 뒤에 이어서 합니다.
import crypto from 'node:crypto';
import { waitUntil } from '@vercel/functions';
import { db } from './_lib.js';
import { decideEntry, decidedContent } from './_entry.js';

const SPKI_ED25519 = Buffer.from('302a300506032b6570032100', 'hex');
const EPHEMERAL = 64;
const API = 'https://discord.com/api/v10';

function verify(raw, signature, timestamp, publicKeyHex) {
  try {
    if (!signature || !timestamp || !publicKeyHex) return false;
    const key = crypto.createPublicKey({
      key: Buffer.concat([SPKI_ED25519, Buffer.from(publicKeyHex, 'hex')]),
      format: 'der',
      type: 'spki',
    });
    return crypto.verify(null, Buffer.from(timestamp + raw), key, Buffer.from(signature, 'hex'));
  } catch {
    return false;
  }
}

const json = (obj, status = 200) =>
  new Response(JSON.stringify(obj), { status, headers: { 'Content-Type': 'application/json' } });
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// Vercel 이 "응답 뒤에도 작업을 이어서 하기"를 지원하는 환경인지
const canContinueAfterResponse = () =>
  typeof globalThis[Symbol.for('@vercel/request-context')]?.get?.()?.waitUntil === 'function';

// 상호작용 토큰으로 보내는 요청 (봇 토큰 불필요, 15분 유효). 지연 응답이 막 도착하기 전이면 한 번 더 시도.
async function hook(i, path, method, body) {
  const url = `${API}/webhooks/${i.application_id}/${i.token}${path}`;
  for (let attempt = 0; attempt < 3; attempt++) {
    const r = await fetch(url, { method, headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) });
    if (r.ok) return true;
    const text = await r.text();
    if (r.status !== 404 || attempt === 2) {
      console.error('상호작용 응답 실패', r.status, text);
      return false;
    }
    await sleep(700);
  }
  return false;
}

// 버튼 한 번 처리 → { message } (DM을 결과로 바꿀 내용) 또는 { error } (본인에게만 보일 안내)
async function handleButton(i) {
  const m = /^ent:(accept|decline):(\d+)$/.exec(i.data?.custom_id || '');
  if (!m) return { error: '알 수 없는 버튼이에요.' };
  const decision = m[1] === 'accept' ? 'accepted' : 'declined';
  const discordId = i.user?.id || i.member?.user?.id;

  try {
    const [profile] = await db(`profiles?discord_id=eq.${encodeURIComponent(discordId)}&select=id,banned`);
    if (!profile) return { error: '사이트에 가입된 디스코드 계정이 아니에요.' };
    if (profile.banned) return { error: '이용할 수 없는 계정이에요.' };

    const r = await decideEntry({ entryId: m[2], decision, actorId: profile.id, fromDm: true });
    const link = i.message?.components?.[0]?.components?.filter((c) => c.style === 5) || [];
    return {
      message: {
        content: decidedContent(r.post.title, r.decision, r.entry.user, r.entry.decided_at || new Date()),
        components: link.length ? [{ type: 1, components: link }] : [],
      },
      notify: r.notify,
    };
  } catch (e) {
    console.error(e);
    return { error: `⚠️ ${e.status ? e.message : '처리 중 오류가 났어요. 사이트에서 다시 시도해 주세요.'}` };
  }
}

// 지연 응답 뒤: 처리 → DM 메시지를 결과로 바꿈 (오류면 본인에게만 보이는 후속 메시지)
async function finish(i) {
  const out = await handleButton(i);
  if (out.error) {
    await hook(i, '', 'POST', { content: out.error, flags: EPHEMERAL });
    return;
  }
  await Promise.allSettled([
    hook(i, '/messages/@original', 'PATCH', out.message),
    out.notify,
  ]);
}

export async function POST(request) {
  const raw = await request.text();
  const ok = verify(
    raw,
    request.headers.get('x-signature-ed25519'),
    request.headers.get('x-signature-timestamp'),
    process.env.DISCORD_PUBLIC_KEY,
  );
  if (!ok) return new Response('invalid request signature', { status: 401 });

  let i;
  try { i = JSON.parse(raw); } catch { return new Response('bad json', { status: 400 }); }

  if (i.type === 1) return json({ type: 1 }); // PING (엔드포인트 등록 확인)
  if (i.type !== 3) return json({ type: 4, data: { content: '지원하지 않는 동작이에요.', flags: EPHEMERAL } });

  if (canContinueAfterResponse()) {
    // 바로 "처리 중"으로 답하고(버튼에 잠깐 로딩 표시), 나머지는 응답 뒤에 처리
    waitUntil(finish(i).catch((e) => console.error('버튼 처리 실패', e)));
    return json({ type: 6 });
  }

  // 응답 뒤 작업을 지원하지 않는 환경(로컬 등): 처리 후 바로 결과로 답함
  const out = await handleButton(i);
  if (out.error) return json({ type: 4, data: { content: out.error, flags: EPHEMERAL } });
  await Promise.race([out.notify?.catch(() => {}), sleep(1500)]);
  return json({ type: 7, data: out.message });
}

export function GET() {
  return new Response('Discord interactions endpoint', { status: 200 });
}
