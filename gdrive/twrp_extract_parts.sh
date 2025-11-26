#!/bin/sh

for f in $(ls data.*.win* | grep "win[0-9]\{3\}$")
do
    tar -xvf "$f"
done

