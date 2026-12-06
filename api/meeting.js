// POST /api/meeting  (관리자만)
//   { action: 'create', day: 'YYYY-MM-DD', time: 'HH:MM', note }  → 회의 확정 + 로켓단 전원에게 DM
//   { action: 'cancel', id }                                       → 회의 취소 + 로켓단 전원에게 DM
//   { action: 'remind' }                                           → 일정 확인을 안 한 단원에게만 DM
// 시간은 한국 시간(KST) 기준
import { db, getUser, getAccess, httpError, sendDM, clip, siteUrl, RED, rocketName } from './_lib.js';

const DAY_RE = /^\d{4}-\d{2}-\d{2}$/;
const TIME_RE = /^([01]\d|2[0-3]):[0-5]\d$/;
const unix = (d) => Math.floor(new Date(d).getTime() / 1000);
const nameOf = rocketName; // 로켓단 DM: 관리자가 정한 표시 닉네임
const kstDay = (d) => new Date(new Date(d).getTime() + 9 * 3600e3).toISOString().slice(0, 10);

function linkRow() {
  const url = siteUrl();
  return url ? [{ type: 1, components: [{ type: 2, style: 5, label: '회의 일정 보기', url: `${url}/#rocket/meet` }] }] : [];
}

// 여러 명에게 DM (디스코드 속도 제한을 피하려고 4명씩)
async function dmAll(people, makePayload) {
  const failed = [];
  let sent = 0;
  for (let i = 0; i < people.length; i += 4) {
    const batch = people.slice(i, i + 4);
    const res = await Promise.all(batch.map((p) => sendDM(p.discord_id, makePayload(p))));
    res.forEach((ok, k) => (ok ? sent++ : failed.push(nameOf(batch[k]))));
  }
  return { sent, failed };
}

async function roster() {
  return (await db('rpc/rocket_roster', { method: 'POST', body: {} })) || [];
}

export default async function handler(req, res) {
  if (req.method !== 'POST') return res.status(405).json({ error: 'POST만 가능합니다' });
  try {
    const user = await getUser(req);
    if (!user) throw httpError(401, '로그인이 필요합니다');
    const me = await getAccess(user.id);
    if (!me.profile || me.profile.banned || !me.admin) throw httpError(403, '회의 확정 · 알림은 관리자만 할 수 있어요.');

    const { action } = req.body || {};

    if (action === 'create') {
      const { day, time } = req.body;
      const note = clip(String(req.body.note || '').trim(), 300);
      if (!DAY_RE.test(day || '') || !TIME_RE.test(time || '')) throw httpError(400, '날짜와 시간을 확인해 주세요.');
      const startsAt = new Date(`${day}T${time}:00+09:00`);
      if (Number.isNaN(startsAt.getTime())) throw httpError(400, '날짜와 시간을 확인해 주세요.');
      if (startsAt <= new Date()) throw httpError(400, '회의 시간은 지금보다 뒤여야 해요.');

      const [meeting] = await db('meetings', {
        method: 'POST',
        body: { starts_at: startsAt.toISOString(), note, created_by: me.profile.id },
      });

      const [people, absences] = await Promise.all([
        roster(),
        db(`meeting_absences?day=eq.${day}&select=user_id,note`),
      ]);
      const absent = new Map((absences || []).map((a) => [a.user_id, a.note]));

      // 회의가 정해졌으니 "내 일정 확인 완료"는 모두 초기화 (불참 체크는 그대로)
      let reset = true;
      try {
        await db('meeting_checks?user_id=not.is.null', { method: 'DELETE', returnRows: false });
      } catch (e) {
        reset = false;
        console.error('일정 확인 초기화 실패 (007 업데이트 전이면 정상)', e.message);
      }
      const absentNames = people.filter((p) => absent.has(p.id)).map(nameOf);
      const t = unix(startsAt);

      const dm = await dmAll(people, (p) => ({
        content: `📌 **로켓단 회의가 잡혔어요!** <t:${t}:F> (<t:${t}:R>)`
          + (absent.has(p.id) ? '\n⚠️ 이날 **불참**으로 표시해 두셨어요. 참석할 수 있게 되면 사이트에서 불참을 취소해 주세요.' : '')
          + (reset ? '\n🗓️ 다음 회의를 위해 일정 확인이 초기화됐어요. 못 오는 날을 체크하고 **내 일정 확인 완료**를 다시 눌러 주세요.' : ''),
        embeds: [{
          title: '📌 로켓단 회의',
          color: RED,
          url: siteUrl() ? `${siteUrl()}/#rocket/meet` : undefined,
          fields: [
            { name: '일시', value: `<t:${t}:F>`, inline: true },
            { name: '확정한 사람', value: nameOf(me.profile), inline: true },
            ...(note ? [{ name: '메모', value: clip(note, 1000) }] : []),
            {
              name: `불참 표시 ${absentNames.length}명 / ${people.length}명`,
              value: absentNames.length ? clip(absentNames.join(', '), 1000) : '없음 🎉',
            },
          ],
          timestamp: new Date().toISOString(),
        }],
        components: linkRow(),
      }));
      return res.status(200).json({ ok: true, meeting, dm, members: people.length, reset });
    }

    if (action === 'cancel') {
      const id = Number(req.body.id);
      if (!Number.isInteger(id) || id <= 0) throw httpError(400, '잘못된 요청이에요.');
      const rows = await db(`meetings?id=eq.${id}&status=eq.set`, { method: 'PATCH', body: { status: 'cancelled' } });
      const meeting = rows?.[0];
      if (!meeting) throw httpError(409, '이미 취소됐거나 없는 회의예요.');

      const people = await roster();
      const t = unix(meeting.starts_at);
      const upcoming = new Date(meeting.starts_at) > new Date();
      const dm = upcoming
        ? await dmAll(people, () => ({
          content: `❌ **로켓단 회의가 취소됐어요.** <t:${t}:F> 회의는 열리지 않아요.`,
          components: linkRow(),
        }))
        : { sent: 0, failed: [] };
      return res.status(200).json({ ok: true, meeting, dm, day: kstDay(meeting.starts_at) });
    }

    if (action === 'remind') {
      let checks;
      try {
        checks = await db('meeting_checks?select=user_id');
      } catch {
        throw httpError(503, '일정 확인 DB가 아직 없어요. Supabase에서 007 업데이트를 실행해 주세요.');
      }
      const done = new Set((checks || []).map((c) => c.user_id));
      const people = (await roster()).filter((p) => !done.has(p.id));
      if (!people.length) throw httpError(409, '모든 단원이 일정 확인을 마쳤어요.');
      const dm = await dmAll(people, () => ({
        content: '🗓️ **로켓단 회의 일정을 확인해 주세요!**\n못 오는 날을 체크하고, 다 했으면 **내 일정 확인 완료**를 눌러 주세요. 못 오는 날이 없어도 확인 버튼은 꼭 눌러 주세요.',
        components: linkRow(),
      }));
      return res.status(200).json({ ok: true, dm, count: people.length });
    }

    throw httpError(400, '알 수 없는 요청이에요.');
  } catch (e) {
    console.error(e);
    return res.status(e.status || 500).json({ ok: false, error: e.message });
  }
}
