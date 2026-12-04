# Edge Router X1: troubleshooting disconnects

## Symptom: the connection drops every hour or so
1. Check the firmware version in the app (Settings > Device > Firmware). Version 4.2.0 had a DHCP lease
   bug that drops clients roughly every 60 minutes. Update to 4.2.1 or later.
2. If the drops started right after a firmware update, power-cycle the router: unplug it for 30 seconds.
3. Move the router away from microwaves and cordless phone bases; switch the 2.4 GHz channel to 1, 6 or 11.
4. If the problem persists after the update and a power cycle, collect the router logs
   (Settings > Support > Export logs) and open a support ticket with priority "normal".

## Symptom: no internet, but Wi-Fi is up
Check the WAN light. Amber means the router gets no address from the ISP modem: restart the modem first,
then the router. If the light stays amber, the customer should contact their ISP.

## Factory reset
Hold the reset button for 10 seconds. All settings are lost; the customer must run setup in the app again.
