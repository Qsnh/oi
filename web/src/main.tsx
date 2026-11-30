import "./styles.css"
import { render } from "@solidjs/web"
import { takeTokenFromUrl } from "./api"
import { App } from "./app"

takeTokenFromUrl()
render(() => <App />, document.getElementById("app")!)
