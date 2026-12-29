local M = {}

function M.load_saved_queries(saved_dir)
  local files, handle = {}, vim.uv.fs_scandir(saved_dir)
  while handle do
    local name = vim.uv.fs_scandir_next(handle)
    if not name then break end
    files[#files + 1] = saved_dir .. "/" .. name
  end
  return files
end

function M.delete_saved_query(path)
  local ok, err = vim.uv.fs_unlink(path)
  return ok and true or false, err
end

function M.rename_saved_query(path, new_path)
  local ok, err = vim.uv.fs_rename(path, new_path)
  return ok and new_path or false, err
end

return M
