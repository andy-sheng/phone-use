"""SpringBoard's active interface orientation, which can differ from the physical pose."""

import asyncio
import contextlib

from pymobiledevice3.services.springboard import SpringBoardServicesService

from devicehubd.protocol import RpcError

# UIInterfaceOrientation values, named by the matching UIDeviceOrientation that the host uses.
# Landscape interface and device orientations are mirror images: interface 3 (home button on
# the right) is the device turned to landscape-left.
_ORIENTATIONS = {1: "portrait", 2: "portraitUpsideDown", 3: "landscapeLeft", 4: "landscapeRight"}


class InterfaceOrientation:
    def __init__(self, rsd):
        self.rsd = rsd
        self.lock = asyncio.Lock()
        self.service: SpringBoardServicesService | None = None

    async def get(self) -> dict:
        async with self.lock:
            # Previews poll this, so keep one service open and reopen it once after a failure.
            for attempt in range(2):
                try:
                    async with asyncio.timeout(3):
                        if self.service is None:
                            service = SpringBoardServicesService(self.rsd)
                            await service.__aenter__()
                            self.service = service
                        value = await self.service.get_interface_orientation()
                    break
                except Exception as error:
                    await self._close()
                    if attempt:
                        raise RpcError("orientationUnavailable", f"SpringBoard did not report its orientation: {error}") from error
        name = _ORIENTATIONS.get(int(value))
        if name is None:
            raise RpcError("orientationUnavailable", f"Unknown SpringBoard orientation {value}")
        return {"orientation": name}

    async def close(self) -> None:
        async with self.lock:
            await self._close()

    async def _close(self) -> None:
        service, self.service = self.service, None
        if service is not None:
            with contextlib.suppress(Exception):
                await service.__aexit__(None, None, None)
