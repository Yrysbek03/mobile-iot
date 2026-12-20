"""Ротация refresh-токенов и обнаружение повторного использования (Lab 5).

Каждый вход открывает «семью» (fam). Для семьи хранится jti единственного
действующего refresh-токена. При /auth/refresh:
  * jti совпал    -> выдаём новую пару, в семье запоминаем новый jti (атомарно);
  * jti не совпал -> этот refresh уже был использован: копия токена у кого-то
                     ещё. Отзываем всю семью — и вор, и владелец должны войти
                     заново (RFC 9700 / OAuth 2.0 Security BCP, refresh rotation).
Хранилище — Redis (переживает рестарт и работает при нескольких воркерах);
если Redis недоступен — память процесса (только для разработки).
"""
import asyncio
import logging

from app.config import settings

log = logging.getLogger("auth.refresh")

_TTL = settings.refresh_ttl_days * 86400

# compare-and-set: сменить jti, только если текущий равен ожидаемому
_CAS = """
if redis.call('GET', KEYS[2]) then return -1 end
local cur = redis.call('GET', KEYS[1])
if cur == ARGV[1] then
  redis.call('SET', KEYS[1], ARGV[2], 'EX', ARGV[3])
  return 1
end
redis.call('SET', KEYS[2], '1', 'EX', ARGV[3])
redis.call('DEL', KEYS[1])
return 0
"""


class RefreshStore:
    def __init__(self) -> None:
        self._redis = None
        self._mem: dict[str, str] = {}
        self._revoked: set[str] = set()
        self._lock = asyncio.Lock()
        try:
            import redis.asyncio as aioredis  # noqa: PLC0415
            self._redis = aioredis.from_url(settings.redis_url, decode_responses=True)
        except Exception:  # noqa: BLE001
            log.warning("redis недоступен — refresh-семьи хранятся в памяти процесса")

    @staticmethod
    def _keys(fam: str) -> list[str]:
        return [f"auth:rt:{fam}", f"auth:rt:revoked:{fam}"]

    async def start(self, fam: str, jti: str, user_id: str | None = None) -> None:
        if self._redis is not None:
            try:
                await self._redis.set(self._keys(fam)[0], jti, ex=_TTL)
                if user_id:   # Lab 11: семьи пользователя — для «выйти везде»
                    await self._redis.sadd(f"auth:user:{user_id}", fam)
                    await self._redis.expire(f"auth:user:{user_id}", _TTL)
                return
            except Exception:  # noqa: BLE001
                log.warning("redis недоступен — переключаюсь на память процесса")
                self._redis = None
        async with self._lock:
            self._mem[fam] = jti

    async def rotate(self, fam: str, old_jti: str, new_jti: str) -> str:
        """'ok' | 'reuse' | 'revoked'."""
        if self._redis is not None:
            try:
                r = await self._redis.eval(_CAS, 2, *self._keys(fam), old_jti, new_jti, _TTL)
                return {1: "ok", 0: "reuse", -1: "revoked"}[int(r)]
            except Exception:  # noqa: BLE001
                log.warning("redis недоступен — переключаюсь на память процесса")
                self._redis = None
        async with self._lock:
            if fam in self._revoked:
                return "revoked"
            if self._mem.get(fam) == old_jti:
                self._mem[fam] = new_jti
                return "ok"
            self._revoked.add(fam)
            self._mem.pop(fam, None)
            return "reuse"


    async def revoke(self, fam: str) -> None:
        """Lab 11: logout — refresh этой сессии больше не обменяется на пару."""
        if self._redis is not None:
            try:
                cur, rev = self._keys(fam)
                await self._redis.set(rev, "1", ex=_TTL)
                await self._redis.delete(cur)
                return
            except Exception:  # noqa: BLE001
                self._redis = None
        async with self._lock:
            self._revoked.add(fam)
            self._mem.pop(fam, None)

    async def revoke_user(self, user_id: str) -> int:
        """Lab 11: «выйти на всех устройствах»."""
        if self._redis is None:
            return 0
        fams = await self._redis.smembers(f"auth:user:{user_id}")
        for f in fams:
            await self.revoke(f)
        await self._redis.delete(f"auth:user:{user_id}")
        return len(fams)


store = RefreshStore()
