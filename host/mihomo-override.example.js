/**
 * JavaScript-only Mihomo override. Do not convert this to YAML rules because
 * a YAML rules override can replace the user's existing ruleset.
 */
function main(config) {
  const listen = "<VMNET_HOST_IP>";
  const pool = ["<NODE_A>", "<NODE_B>", "<NODE_C>"];
  const primaries = { 1: "<NODE_A>", 2: "<NODE_B>", 3: "<NODE_C>", 4: "<NODE_A>", 5: "<NODE_B>" };
  config.listeners = Array.isArray(config.listeners) ? config.listeners : [];
  config["proxy-groups"] = Array.isArray(config["proxy-groups"]) ? config["proxy-groups"] : [];
  const available = new Set((config.proxies || []).map((item) => item.name));
  for (let slot = 1; slot <= 5; slot += 1) {
    const group = `VM${slot}-Exit`;
    const names = [primaries[slot], ...pool].filter((name, index, all) => name && all.indexOf(name) === index && available.has(name));
    const proxies = names.length ? [...names, "REJECT"] : ["REJECT"];
    config["proxy-groups"] = config["proxy-groups"].filter((item) => item.name !== group);
    config["proxy-groups"].push({ name: group, type: "select", proxies });
    const listener = `vm${slot}-mixed`;
    config.listeners = config.listeners.filter((item) => item.name !== listener);
    config.listeners.push({ name: listener, type: "mixed", listen, port: 17890 + slot, proxy: group, udp: true });
  }
  return config;
}
