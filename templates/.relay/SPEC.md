# 项目总目标与约束（长期稳定）

- **项目**：PROJECT (`<HOST_PROJECT_DIR>` / `~/project`)
- **架构与红线**：见仓库根目录及上级 `AGENTS.md`（禁止冗余校验与无关文件修改）。
- **常用构建与测试命令**：
  - （按需补充：前端 / 后端 / 原生编译命令，Windows 本地编译请限 `-j 4`、Linux 限 `-j 6`）

- Git gate：默认使用 host/git-only-gate.ps1，它以 .NET BaseStream.CopyToAsync 转发二进制 pack 数据。host/git-only-gate.py 是可选 Python 替代实现，由 install.ps1 按需复制。
