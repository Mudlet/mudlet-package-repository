-- Requires:
-- sudo apt install libzzip-dev
-- sudo luarocks install json-lua
-- sudo luarocks install luazip
-- sudo luarocks install luafilesystem

local json = require "JSON"
local zip = require "zip"
local lfs = require "lfs"
local yajl = require "yajl"

-- Create icons directory if it doesn't exist
lfs.mkdir("packages/icons")


local function urlEncode(str)
    local encodeChars = {
        -- [" "] = "%20", -- spaces are commented out for better URL aesthetic
        ["!"] = "%21",
        ["#"] = "%23",
        ["$"] = "%24",
        ["%"] = "%25",
        ["&"] = "%26",
        ["'"] = "%27",
        ["("] = "%28",
        [")"] = "%29",
        ["*"] = "%2A",
        ["+"] = "%2B",
        [","] = "%2C",
        ["/"] = "%2F",
        [":"] = "%3A",
        [";"] = "%3B",
        ["="] = "%3D",
        ["?"] = "%3F",
        ["@"] = "%40",
        ["["] = "%5B",
        ["]"] = "%5D"
    }

  return str:gsub("[^%w]", encodeChars)
end

-- When each package landed, according to git rather than to the filesystem. A checkout
-- has no upload dates to report: git writes every file at clone time, so dating packages
-- by their mtime makes the entire repository look like it was uploaded today.
local function readUploadTimes()
    local times = {}

    -- One walk of the history, newest first, so the first commit that names a path is the
    -- one that last touched it. --first-parent -m dates a package by the commit that
    -- brought it into this branch, which for a merged pull request is the merge itself and
    -- not whenever the branch happened to be written. quotePath off keeps non-ASCII
    -- filenames spelled the way the package loop below sees them, rather than as escapes.
    local out = io.popen("git -c core.quotePath=false log --first-parent -m --format=@%ct --name-only -- packages")
    if not out then return times end

    local commitTime
    for line in out:lines() do
        local timestamp = line:match("^@(%d+)$")
        if timestamp then
            commitTime = tonumber(timestamp)
        elseif commitTime and line ~= "" and not times[line] then
            times[line] = commitTime
        end
    end
    out:close()

    return times
end

local uploadTimes = readUploadTimes()

local function getUploadTime(filepath)
    -- Not committed yet: a package the history has never seen is as new as it gets.
    return uploadTimes[filepath] or os.time()
end

local function clearPackageVariables()
    mpackage = nil
    author = nil
    title = nil
    description = nil
    created = nil
    version = nil
    icon = nil
end

local function extractIcon(zfile, packageName, iconName)
    if not iconName then return nil end

    local iconPath = ".mudlet/Icon/" .. iconName
    local iconFile, err = zfile:open(iconPath)
    if not iconFile then return nil end

    local iconData = iconFile:read("*a")
    iconFile:close()

    -- Get the file extension from iconName
    local extension = iconName:match("^.+(%..+)$") or ".png"

    -- Save icon with URL-encoded package name and original extension
    local iconFilename = "packages/icons/" .. urlEncode(packageName) .. extension
    local f = io.open(iconFilename, "wb")
    if f then
        f:write(iconData)
        f:close()
        return iconFilename
    end
    return nil
end

local pkg = {}

-- Packages on main that could not be indexed. Skipping one quietly drops it from the
-- listing with no signal, so they are collected and fail the run once the loop is done.
local failures = {}

-- Only package archives belong in the listing. The glob also matches the index itself and
-- the icons directory, whose header and contents ls prints as well. Those were what the
-- old silent skip was really for, so filter them out by name: then a package that will not
-- open can be treated as the error it is.
local function isPackageFile(path)
    return path:match("^packages/[^/]+%.mpackage$") or path:match("^packages/[^/]+%.zip$")
end

-- Returns the listing entry for one package, or nil and the reason it cannot have one.
local function readPackage(file)
    local zfile, err = zip.open(file)
    if not zfile then
        return nil, "not a readable zip archive (" .. tostring(err) .. ")"
    end

    local f1 = zfile:open('config.lua')
    if not f1 then
        zfile:close()
        return nil, "has no config.lua"
    end
    local s1 = f1:read("*a")
    f1:close()

    -- output config.lua and run it to gather the variables inside
    local infoFile = io.open("config.lua", "w+")
    infoFile:write(s1)
    infoFile:close()
    local ok, runErr = pcall(dofile, "config.lua")
    if not ok then
        zfile:close()
        return nil, "its config.lua does not run: " .. tostring(runErr)
    end

    -- Extract icon if present
    local iconUrl = nil
    if icon then
        iconUrl = extractIcon(zfile, mpackage, icon)
    end
    zfile:close()

    return {
        ["mpackage"] = mpackage,
        ["author"] = author,
        ["title"] = title,
        ["description"] = description,
        ["created"] = created,
        ["version"] = version,
        ["uploaded"] = getUploadTime(file),
        ["filename"] = (file:gsub("packages/", "")),
        ["icon"] = iconUrl
    }
end

local function encodeIndex(packages)
    local index = { ["name"] = "mudlet package repository listing", ["updated"] = os.date("%c"), ["packages"] = packages }
    return json:encode_pretty(index, nil, { pretty = true, align_keys = true, array_newline = true, indent = "  " })
end

print("Running creation loop...")

-- loop through all package files in the directory
local packagecount = 0
for file in io.popen("ls -pa packages/*"):lines() do
    if isPackageFile(file) then
        clearPackageVariables()
        print("Found "..file)

        local entry, err = readPackage(file)
        if entry then
            table.insert(pkg, entry)
            packagecount = packagecount + 1
        else
            print("FAILED " .. file .. ": " .. err)
            table.insert(failures, file .. ": " .. err)
        end
    end
end

print("Finished processing " .. packagecount .. " packages in the repository.")

-- Leaving the old index in place is not a harmless no-op: the workflow sees an unchanged
-- tree, reports success, and mpkg keeps serving a stale listing (#824). Stop with an
-- error before anything is written, so the run fails and files its issue.
if #failures > 0 then
    error(#failures .. " package(s) on main could not be indexed:\n  " .. table.concat(failures, "\n  "), 0)
end
if packagecount == 0 then
    error("No packages were indexed: packages/ holds no .mpackage or .zip files.", 0)
end

-- Write the index once, now that it is complete, and only after checking that it parses.
local content = encodeIndex(pkg)
local success, result = pcall(yajl.to_value, content)
if not success then
    -- Name the culprit: encode the entries one at a time and report the first that breaks.
    for _, entry in ipairs(pkg) do
        if not pcall(yajl.to_value, encodeIndex({ entry })) then
            error("Generated JSON failed YAJL validation at package " .. tostring(entry.mpackage) .. " (" .. entry.filename .. "): " .. tostring(result), 0)
        end
    end
    error("Generated JSON failed YAJL validation: " .. tostring(result), 0)
end

local indexFile = io.open("packages/mpkg.packages.json", "w+")
indexFile:write(content)
indexFile:close()
