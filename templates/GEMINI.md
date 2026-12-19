# 跨会话自动接续规则
1. 【开工必读】每次开启全新对话时，必须先主动读取 `.relay/SPEC.md`、`.relay/STATE.md`、`.relay/PITFALLS.md` 并执行 `git log -n 3 --stat`，向用户简述当前进度与避坑点后再继续开发。
2. 【收工交接】当用户输入“准备交接”时，必须将本轮已改文件、精确到文件/函数名的未完成断点、最近编译测试结果更新至 `.relay/STATE.md`，并将新踩的坑追加至 `.relay/PITFALLS.md`。
