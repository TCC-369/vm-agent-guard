# 踩坑避雷录

> 记录“试过方案 A 因原因 B 失败，改走方案 C”，防止下一槽位重复踩坑。

- 示例：本地裸仓库无 Git LFS 服务端，拉取或推送必须带 `GIT_LFS_SKIP_SMUDGE=1`（使用 `relay-clone` / `relay-in` / `relay-out` 已内置）。
