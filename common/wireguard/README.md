# Common Wireguard

Create a Wireguard mesh between personal devices by relaying them through a VPS with a stable IP.

## How It Works

`mesh.sh` creates the `wg0` interface on the VPS and `wg0` and `wg1` interfaces on devices.

All devices connect to the VPS via the `wg0` interface as a tunnel to get data from the `wg1` interface to other peers on that subnet.

