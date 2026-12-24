# SPDX-License-Identifier: Apache-2.0
# run_2mhz.py: gpihost.run() as a user calls it, at a slow chip clock.
check("gpihost.run()", gpihost.run(2_000_000))
check("gpihost.run() a second time", gpihost.run(2_000_000))
