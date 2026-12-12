# han-owrt-avm

> Flash OpenWrt onto AVM devices through a spare wired NIC, on any Linux host.
> The NIC lives in its own network namespace for the whole session; the egress NIC is never touched.

- Check which NIC would be used (read-only):

`han-owrt-avm detect`

- List the device profiles and whether each is verified on real hardware:

`han-owrt-avm models`

- Do everything, guided — asks for the device, pauses at each power-cycle and before writing:

`han-owrt-avm run`

- Same, with device and NIC named up front (default release: current stable):

`han-owrt-avm run --model {{7530}} --iface {{enp0s13f0u1u4u4}}`

- Download and verify a release ahead of time (oldstable is the oldest accepted):

`han-owrt-avm fetch --model {{7530}} --release {{24.10.8}}`

- Step by step: boot OpenWrt into RAM, back up the flash, make it permanent:

`han-owrt-avm boot --model {{7530}} && han-owrt-avm backup && han-owrt-avm install`

- First run on an unverified model (stops after the backup without `--unverified`):

`han-owrt-avm run --model {{7520}} --unverified`

- Give the NIC back to the host when done or after aborting:

`han-owrt-avm teardown`
