"""RCIP decides who may talk to whom (docs/adr/0001 in rcip-ux), so only its backend's
system user may create rooms, invite people, or claim room aliases. Users can still send
messages, react, reply, leave and read in the rooms RCIP put them in."""

from synapse.api.errors import Codes
from synapse.module_api import NOT_SPAM, ModuleApi


class RcipPolicy:
    def __init__(self, config: dict, api: ModuleApi):
        self.system_user = config["system_user"]
        api.register_spam_checker_callbacks(
            user_may_create_room=self._create_room,
            user_may_invite=self._invite,
            user_may_create_room_alias=self._create_alias,
            user_may_publish_room=self._publish,
        )

    @staticmethod
    def parse_config(config: dict) -> dict:
        if not config.get("system_user"):
            raise ValueError("rcip_policy needs system_user")
        return config

    def _only_system(self, user_id: str):
        return NOT_SPAM if user_id == self.system_user else Codes.FORBIDDEN

    async def _create_room(self, user_id, *_):
        return self._only_system(user_id)

    async def _invite(self, inviter, *_):
        return self._only_system(inviter)

    async def _create_alias(self, user_id, *_):
        return self._only_system(user_id)

    async def _publish(self, user_id, *_):
        return Codes.FORBIDDEN  # nothing goes in the public room directory
