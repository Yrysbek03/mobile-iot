"""Lab 5: эталон ротации refresh-токенов с reuse detection.

Если в шаблоне курса это уже реализовано — используйте его и сверьтесь
с логикой ниже (для защиты и отчёта). Хранилище — Redis.

Идея: все refresh-токены одной сессии образуют «семью» (family_id).
  * при /auth/refresh старый токен помечается used и выдаётся новый;
  * если ПОВТОРНО пришёл уже использованный токен — это кража/повтор:
    отзываем ВСЮ семью (сессию), оба держателя разлогиниваются;
  * /auth/logout отзывает семью; /auth/logout-all — все семьи пользователя.
"""
import json
import secrets
import time

ACCESS_TTL = 15 * 60
REFRESH_TTL = 30 * 24 * 3600


class ReuseDetected(Exception):
    pass


class InvalidRefresh(Exception):
    pass


class RefreshStore:
    def __init__(self, redis):
        self.r = redis

    async def issue(self, user_id: str, family_id: str | None = None, device: str = "") -> str:
        family_id = family_id or secrets.token_hex(8)
        token = f"{family_id}.{secrets.token_urlsafe(32)}"
        await self.r.set(f"rt:{token}", json.dumps({"uid": user_id, "fam": family_id, "used": False}),
                         ex=REFRESH_TTL)
        await self.r.sadd(f"fam:{user_id}", family_id)
        await self.r.hset(f"famsess:{family_id}", mapping={"uid": user_id, "device": device,
                                                           "last_used": int(time.time())})
        return token

    async def rotate(self, token: str) -> tuple[str, str]:
        raw = await self.r.get(f"rt:{token}")
        if raw is None:
            raise InvalidRefresh()
        rec = json.loads(raw)
        if await self.r.sismember("revoked_families", rec["fam"]):
            raise InvalidRefresh()
        if rec["used"]:
            # повторное использование -> отзываем всю сессию
            await self.r.sadd("revoked_families", rec["fam"])
            raise ReuseDetected()
        rec["used"] = True
        await self.r.set(f"rt:{token}", json.dumps(rec), ex=REFRESH_TTL)
        new = await self.issue(rec["uid"], family_id=rec["fam"])
        return rec["uid"], new

    async def revoke_family(self, token: str) -> None:
        raw = await self.r.get(f"rt:{token}")
        if raw:
            await self.r.sadd("revoked_families", json.loads(raw)["fam"])

    async def revoke_all(self, user_id: str) -> None:
        fams = await self.r.smembers(f"fam:{user_id}")
        if fams:
            await self.r.sadd("revoked_families", *fams)

# В роутере /auth/refresh:
#   try: uid, new_rt = await store.rotate(body.refresh_token)
#   except ReuseDetected: log.warning("refresh reuse detected uid=?"); raise HTTPException(401, "refresh token reuse detected")
#   except InvalidRefresh: raise HTTPException(401, "invalid refresh token")
#   return {"access_token": make_access(uid), "refresh_token": new_rt, "token_type": "bearer", "expires_in": ACCESS_TTL}
